# Runtime-owned read-only local stdio MCP inspection server for Gemini review.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReviewRoot,
  [Parameter(Mandatory = $true)][string]$InventoryPath,
  [Parameter(Mandatory = $true)][string]$InventorySha256
)
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ReviewRoot) -or $ReviewRoot -cnotmatch '\A[A-Za-z]:\\' -or
    $ReviewRoot.Contains('/') -or $ReviewRoot -match '[\x00-\x1f\x7f]') {
  throw 'ReviewRoot must be a canonical absolute local drive path'
}
$rootFull = [IO.Path]::GetFullPath($ReviewRoot).TrimEnd('\')
if ($rootFull.Length -lt 4 -or
    -not [string]::Equals($rootFull, $ReviewRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) -or
    -not [IO.Directory]::Exists($rootFull) -or
    (([IO.File]::GetAttributes($rootFull) -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
  throw 'ReviewRoot must be an existing ordinary non-reparse non-root directory'
}
if ([string]::IsNullOrWhiteSpace($InventoryPath) -or $InventoryPath -cnotmatch '\A[A-Za-z]:\\' -or
    $InventoryPath.Contains('/') -or $InventoryPath -match '[\x00-\x1f\x7f]' -or
    $InventorySha256 -cnotmatch '\A[0-9a-f]{64}\z') {
  throw 'InventoryPath and InventorySha256 must be canonical'
}

# Producer maximum across prepared inputs: Get-CrgPreparedHistoryBounds().RenderedBytes
# = 4 * (2 * 12 * 2097152) + 65536 = 201392128 bytes (also covers 32 MiB blobs and
# 20 MiB ordinary evidence buffers without dropping valid prepared files).
# Shared inventory ceiling (64 MiB): each domain tree listing is bounded to
# 16 MiB (Read-CrgCentralTreeBytes); compact crg-gemini-snapshot-inventory v1
# lines expand >=55-byte ls-tree records by at most 93/55 (<1.70x) for files
# and shrink explicit empty directories (<1.0x), so every valid prepared pair
# fits strictly below 64 MiB while streaming in 64 KiB chunks.
$script:CrgMcpMaxEntryBytes = 201392128
$script:CrgMcpMaxInventoryBytes = 67108864L
$script:CrgMcpMaxPathLength = 32767
$script:CrgMcpMaxFrameBytes = 131072
$script:CrgMcpMaxRawReadBytes = 65536

if (-not ('CrgGeminiMcp.PinnedReadV6' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
namespace CrgGeminiMcp {
  using System;
  using System.Collections.Generic;
  using System.Globalization;
  using System.IO;
  using System.Runtime.InteropServices;
  using System.Security.Cryptography;
  using System.Text;
  using Microsoft.Win32.SafeHandles;

  public sealed class CrgInventoryEntry {
    public readonly string Path;
    public readonly string FullPath;
    public readonly long Length;
    public readonly string Sha256;

    public CrgInventoryEntry(string path, string fullPath, long length, string sha256) {
      this.Path = path;
      this.FullPath = fullPath;
      this.Length = length;
      this.Sha256 = sha256;
    }
  }

  public sealed class CrgLoadedInventory {
    public readonly CrgInventoryEntry[] Entries;
    public readonly Dictionary<string, CrgInventoryEntry> ByPath;
    public readonly HashSet<string> DirPrefixes;

    public CrgLoadedInventory(CrgInventoryEntry[] entries, Dictionary<string, CrgInventoryEntry> byPath, HashSet<string> dirPrefixes) {
      this.Entries = entries;
      this.ByPath = byPath;
      this.DirPrefixes = dirPrefixes;
    }
  }

  public sealed class CrgJsonNode {
    public readonly string Kind;
    public readonly string StringValue;
    public readonly long IntValue;
    public readonly bool BoolValue;
    public readonly Dictionary<string, CrgJsonNode> Members;
    public readonly List<CrgJsonNode> Items;

    public CrgJsonNode(string kind, string strVal, long intVal, bool boolVal, Dictionary<string, CrgJsonNode> members, List<CrgJsonNode> items) {
      this.Kind = kind;
      this.StringValue = strVal;
      this.IntValue = intVal;
      this.BoolValue = boolVal;
      this.Members = members;
      this.Items = items;
    }

    public bool TryGetField(string name, out CrgJsonNode value) {
      if (Members != null) { return Members.TryGetValue(name, out value); }
      value = null;
      return false;
    }
  }

  public sealed class PinnedTextFile : IDisposable {
    public const int CheckpointStride = 256;
    public const long MaxGrepLineBytes = 4194304L;
    private FileStream stream;
    private readonly long[] checkpointStarts;
    private readonly byte[] readBuf;
    private readonly byte[] scanBuf;
    private readonly char[] charBuf;
    // Bounded sequential line cursor, buffered scan window, and intra-line
    // continuation checkpoints keep sequential cached paging, grep sweeps, and
    // cached long-line continuations O(page) (uncached seeks scan from the
    // nearest sparse 256-line checkpoint and decode from line start to charOffset).
    private int cursorLine;
    private long cursorStartByte;
    private long cursorEndByte;
    private long cursorNextLineByte;
    private long scanBufFileStart;
    private int scanBufLen;
    private readonly List<long> contLine;
    private readonly List<int> contChar;
    private readonly List<long> contByte;

    public readonly long ByteLength;
    public readonly long ContentStart;
    public readonly bool IsText;
    public readonly string NonTextReason;
    public readonly int TotalLines;
    public readonly bool HasUtf8Bom;
    public readonly long LfOnlyCount;
    public readonly long CrLfCount;
    public readonly long BareCrCount;
    public readonly bool EndsWithNewline;
    public readonly long EstimatedMemoryBytes;

    internal PinnedTextFile(FileStream stream, long byteLength, long contentStart, long[] checkpointStarts,
      int totalLines, bool isText, string nonTextReason, bool hasBom, long lfOnly, long crLf, long bareCr, bool endsWithNewline) {
      this.stream = stream;
      this.ByteLength = byteLength;
      this.ContentStart = contentStart;
      this.checkpointStarts = checkpointStarts ?? new long[0];
      this.TotalLines = totalLines;
      this.IsText = isText;
      this.NonTextReason = nonTextReason;
      this.HasUtf8Bom = hasBom;
      this.LfOnlyCount = lfOnly;
      this.CrLfCount = crLf;
      this.BareCrCount = bareCr;
      this.EndsWithNewline = endsWithNewline;
      this.readBuf = new byte[65536];
      this.scanBuf = new byte[65536];
      this.charBuf = new char[65544];
      this.cursorLine = -1;
      this.scanBufFileStart = -1;
      this.scanBufLen = 0;
      this.contLine = new List<long>();
      this.contChar = new List<int>();
      this.contByte = new List<long>();
      this.EstimatedMemoryBytes = ((long)this.checkpointStarts.Length * 8L) + (long)this.readBuf.Length + (long)this.scanBuf.Length + ((long)this.charBuf.Length * 2L) + 4096L;
    }

    private void GetLineBounds(int lineIndex, out long startByte, out long endByte) {
      if (lineIndex < 0 || lineIndex >= TotalLines) { throw new ArgumentOutOfRangeException("lineIndex"); }
      if (lineIndex == cursorLine) {
        startByte = cursorStartByte;
        endByte = cursorEndByte;
        return;
      }
      int curIdx;
      long pos;
      if (cursorLine >= 0 && lineIndex == cursorLine + 1 && cursorNextLineByte <= ByteLength) {
        curIdx = lineIndex;
        pos = cursorNextLineByte;
      } else {
        int cp = lineIndex / CheckpointStride;
        curIdx = cp * CheckpointStride;
        pos = checkpointStarts[cp];
      }
      long curLineStart = pos;
      bool prevWasCr = false;
      while (pos < ByteLength) {
        if (scanBufLen <= 0 || pos < scanBufFileStart || pos >= scanBufFileStart + scanBufLen) {
          stream.Seek(pos, SeekOrigin.Begin);
          int toRead = (int)Math.Min((long)scanBuf.Length, ByteLength - pos);
          int n = stream.Read(scanBuf, 0, toRead);
          if (n <= 0) { throw new IOException("pinned line scan was truncated"); }
          scanBufFileStart = pos;
          scanBufLen = n;
        }
        int bufIdx = (int)(pos - scanBufFileStart);
        int bufEnd = scanBufLen;
        for (int i = bufIdx; i < bufEnd; i++) {
          byte b = scanBuf[i];
          long absPos = scanBufFileStart + i;
          if (b == 10) {
            long lineEnd = prevWasCr ? (absPos - 1) : absPos;
            if (curIdx == lineIndex) {
              cursorLine = lineIndex;
              cursorStartByte = curLineStart;
              cursorEndByte = lineEnd;
              cursorNextLineByte = absPos + 1;
              startByte = curLineStart;
              endByte = lineEnd;
              return;
            }
            curIdx++;
            curLineStart = absPos + 1;
            prevWasCr = false;
          } else {
            prevWasCr = (b == 13);
          }
        }
        pos = scanBufFileStart + bufEnd;
      }
      if (curIdx == lineIndex) {
        cursorLine = lineIndex;
        cursorStartByte = curLineStart;
        cursorEndByte = ByteLength;
        cursorNextLineByte = ByteLength;
        startByte = curLineStart;
        endByte = ByteLength;
        return;
      }
      throw new IOException("pinned line index exceeded file content");
    }

    private static int Utf8ByteCountForChar(char c) {
      if (c <= 0x7F) { return 1; }
      if (c <= 0x7FF) { return 2; }
      return 3;
    }

    private bool TryGetContinuationByte(int lineIndex, int charOffset, out long byteOffset) {
      for (int i = contLine.Count - 1; i >= 0; i--) {
        if (contLine[i] == lineIndex && contChar[i] == charOffset) {
          byteOffset = contByte[i];
          return true;
        }
      }
      byteOffset = 0;
      return false;
    }

    private void SaveContinuationByte(int lineIndex, int charOffset, long byteOffset) {
      for (int i = 0; i < contLine.Count; i++) {
        if (contLine[i] == lineIndex && contChar[i] == charOffset) {
          contByte[i] = byteOffset;
          return;
        }
      }
      if (contLine.Count >= 8) {
        contLine.RemoveAt(0);
        contChar.RemoveAt(0);
        contByte.RemoveAt(0);
      }
      contLine.Add(lineIndex);
      contChar.Add(charOffset);
      contByte.Add(byteOffset);
    }

    public string ReadLineSlice(int lineIndex, int charOffset, int maxUtf8Bytes, out int nextCharOffset, out long lineByteLength, out bool truncated, out bool pastEnd) {
      if (stream == null) { throw new ObjectDisposedException("PinnedTextFile"); }
      if (!IsText) { throw new InvalidOperationException(NonTextReason ?? "file is not UTF-8 text"); }
      if (charOffset < 0) { throw new ArgumentOutOfRangeException("charOffset"); }
      if (maxUtf8Bytes < 4) { throw new ArgumentOutOfRangeException("maxUtf8Bytes"); }

      long lineStart, lineEnd;
      GetLineBounds(lineIndex, out lineStart, out lineEnd);
      lineByteLength = lineEnd - lineStart;

      long seekStart = lineStart;
      int seenChars = 0;
      if (charOffset > 0) {
        long cachedByte;
        if (TryGetContinuationByte(lineIndex, charOffset, out cachedByte) && cachedByte >= lineStart && cachedByte <= lineEnd) {
          seekStart = cachedByte;
          seenChars = charOffset;
        }
      }

      long curFileByte = seekStart;
      long remaining = lineEnd - seekStart;
      stream.Seek(seekStart, SeekOrigin.Begin);

      Decoder decoder = new UTF8Encoding(false, true).GetDecoder();
      StringBuilder sb = new StringBuilder();
      int outBytes = 0;
      bool reachedLimit = false;
      bool pendingHigh = false;
      char highChar = '\0';

      while (remaining > 0 && !reachedLimit) {
        int toRead = (int)Math.Min((long)readBuf.Length, remaining);
        int n = stream.Read(readBuf, 0, toRead);
        if (n <= 0) { throw new IOException("pinned line read was truncated"); }
        remaining -= n;
        bool isFinal = (remaining == 0);
        int bytePos = 0;
        int byteRem = n;
        while ((byteRem > 0 || isFinal) && !reachedLimit) {
          int bytesUsed, charsUsed;
          bool completed;
          decoder.Convert(readBuf, bytePos, byteRem, charBuf, 0, charBuf.Length, isFinal, out bytesUsed, out charsUsed, out completed);
          bytePos += bytesUsed;
          byteRem -= bytesUsed;
          for (int i = 0; i < charsUsed; i++) {
            char c = charBuf[i];
            if (pendingHigh) {
              if (charOffset == seenChars + 1) {
                throw new ArgumentOutOfRangeException("charOffset", "charOffset splits a UTF-16 surrogate pair");
              }
              int pairBytes = 4;
              if (seenChars >= charOffset) {
                if (outBytes + pairBytes > maxUtf8Bytes) {
                  reachedLimit = true;
                  pendingHigh = false;
                  break;
                }
                sb.Append(highChar);
                sb.Append(c);
                outBytes += pairBytes;
              }
              seenChars += 2;
              curFileByte += pairBytes;
              pendingHigh = false;
              continue;
            }
            if (char.IsHighSurrogate(c)) {
              pendingHigh = true;
              highChar = c;
              continue;
            }
            int cBytes = Utf8ByteCountForChar(c);
            if (seenChars >= charOffset) {
              if (outBytes + cBytes > maxUtf8Bytes) {
                reachedLimit = true;
                break;
              }
              sb.Append(c);
              outBytes += cBytes;
            }
            seenChars++;
            curFileByte += cBytes;
          }
          if (byteRem == 0 && (!isFinal || completed)) { break; }
        }
      }

      pastEnd = (charOffset > 0 && !reachedLimit && sb.Length == 0 && curFileByte >= lineEnd);
      nextCharOffset = seenChars;
      truncated = reachedLimit || (curFileByte < lineEnd);
      if (truncated) {
        SaveContinuationByte(lineIndex, nextCharOffset, curFileByte);
      }
      return sb.ToString();
    }

    public bool TryReadLineForGrep(int lineIndex, long maxLineBytes, out string text, out long lineByteLength) {
      if (stream == null) { throw new ObjectDisposedException("PinnedTextFile"); }
      if (!IsText) { throw new InvalidOperationException(NonTextReason ?? "file is not UTF-8 text"); }
      long lineStart, lineEnd;
      GetLineBounds(lineIndex, out lineStart, out lineEnd);
      long remaining = lineEnd - lineStart;
      lineByteLength = remaining;
      if (remaining > maxLineBytes) {
        text = null;
        return false;
      }
      if (remaining == 0) {
        text = String.Empty;
        return true;
      }
      if (scanBufLen > 0 && lineStart >= scanBufFileStart && lineEnd <= scanBufFileStart + scanBufLen) {
        text = new UTF8Encoding(false, true).GetString(scanBuf, (int)(lineStart - scanBufFileStart), (int)remaining);
        return true;
      }
      stream.Seek(lineStart, SeekOrigin.Begin);
      if (remaining <= readBuf.Length) {
        int off = 0;
        int len = (int)remaining;
        while (off < len) {
          int n = stream.Read(readBuf, off, len - off);
          if (n <= 0) { throw new IOException("pinned line read was truncated"); }
          off += n;
        }
        text = new UTF8Encoding(false, true).GetString(readBuf, 0, len);
        return true;
      }
      Decoder decoder = new UTF8Encoding(false, true).GetDecoder();
      StringBuilder sb = new StringBuilder((int)Math.Min(remaining, 1048576L));
      while (remaining > 0) {
        int toRead = (int)Math.Min((long)readBuf.Length, remaining);
        int n = stream.Read(readBuf, 0, toRead);
        if (n <= 0) { throw new IOException("pinned line read was truncated"); }
        remaining -= n;
        bool isFinal = (remaining == 0);
        int bytePos = 0;
        int byteRem = n;
        while (byteRem > 0 || isFinal) {
          int bytesUsed, charsUsed;
          bool completed;
          decoder.Convert(readBuf, bytePos, byteRem, charBuf, 0, charBuf.Length, isFinal, out bytesUsed, out charsUsed, out completed);
          sb.Append(charBuf, 0, charsUsed);
          bytePos += bytesUsed;
          byteRem -= bytesUsed;
          if (byteRem == 0 && (!isFinal || completed)) { break; }
        }
      }
      text = sb.ToString();
      return true;
    }

    public byte[] ReadRawBytes(long offset, int maxLength) {
      if (stream == null) { throw new ObjectDisposedException("PinnedTextFile"); }
      if (offset < 0 || offset > ByteLength) { throw new ArgumentOutOfRangeException("offset"); }
      if (maxLength < 0) { throw new ArgumentOutOfRangeException("maxLength"); }
      int toRead = (int)Math.Min((long)maxLength, ByteLength - offset);
      byte[] data = new byte[toRead];
      if (toRead == 0) { return data; }
      stream.Seek(offset, SeekOrigin.Begin);
      int pos = 0;
      while (pos < toRead) {
        int n = stream.Read(data, pos, toRead - pos);
        if (n <= 0) { throw new IOException("pinned raw byte read was truncated"); }
        pos += n;
      }
      return data;
    }

    public void Dispose() {
      if (stream != null) {
        stream.Dispose();
        stream = null;
      }
    }
  }

  public static class PinnedReadV6 {
    [StructLayout(LayoutKind.Sequential)]
    struct BY_HANDLE_FILE_INFORMATION {
      public uint FileAttributes;
      public uint CreationTimeLow, CreationTimeHigh;
      public uint LastAccessTimeLow, LastAccessTimeHigh;
      public uint LastWriteTimeLow, LastWriteTimeHigh;
      public uint VolumeSerialNumber;
      public uint FileSizeHigh, FileSizeLow;
      public uint NumberOfLinks;
      public uint FileIndexHigh, FileIndexLow;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out BY_HANDLE_FILE_INFORMATION info);

    // Complete RFC 8259 DOM parser. Preserves JSON strings without timestamp
    // conversion and validates exact integer tokens without double rounding.
    // Distinguishes malformed JSON syntax (FormatException -> JSON-RPC -32700)
    // from valid JSON violating the object/unique-key contract (InvalidDataException -> -32600).
    public static CrgJsonNode ParseStrictObject(string text) {
      if (String.IsNullOrEmpty(text)) { throw new FormatException("empty JSON input"); }
      int pos = 0;
      SkipWs(text, ref pos);
      if (pos >= text.Length) { throw new FormatException("empty JSON input"); }
      bool hasDuplicateKey = false;
      CrgJsonNode root = ParseValue(text, ref pos, 0, ref hasDuplicateKey);
      SkipWs(text, ref pos);
      if (pos != text.Length) { throw new FormatException("trailing content after JSON value"); }
      if (root.Kind != "object") { throw new InvalidDataException("JSON root must be an object"); }
      if (hasDuplicateKey) { throw new InvalidDataException("duplicate or case-aliased JSON object member"); }
      return root;
    }

    static void SkipWs(string s, ref int pos) {
      while (pos < s.Length) {
        char c = s[pos];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') { pos++; }
        else { break; }
      }
    }

    static CrgJsonNode ParseValue(string s, ref int pos, int depth, ref bool hasDuplicateKey) {
      if (depth > 64) { throw new FormatException("JSON exceeds nesting bound"); }
      SkipWs(s, ref pos);
      if (pos >= s.Length) { throw new FormatException("unexpected end of JSON value"); }
      char c = s[pos];
      if (c == '{') { return ParseObject(s, ref pos, depth + 1, ref hasDuplicateKey); }
      if (c == '[') { return ParseArray(s, ref pos, depth + 1, ref hasDuplicateKey); }
      if (c == '"') { return new CrgJsonNode("string", ParseString(s, ref pos), 0L, false, null, null); }
      if (c == 't') { ExpectLiteral(s, ref pos, "true"); return new CrgJsonNode("bool", null, 0L, true, null, null); }
      if (c == 'f') { ExpectLiteral(s, ref pos, "false"); return new CrgJsonNode("bool", null, 0L, false, null, null); }
      if (c == 'n') { ExpectLiteral(s, ref pos, "null"); return new CrgJsonNode("null", null, 0L, false, null, null); }
      if (c == '-' || (c >= '0' && c <= '9')) { return ParseNumber(s, ref pos); }
      throw new FormatException("unexpected JSON token");
    }

    static CrgJsonNode ParseObject(string s, ref int pos, int depth, ref bool hasDuplicateKey) {
      if (depth > 64) { throw new FormatException("JSON exceeds nesting bound"); }
      pos++;
      SkipWs(s, ref pos);
      Dictionary<string, CrgJsonNode> members = new Dictionary<string, CrgJsonNode>(StringComparer.Ordinal);
      if (pos < s.Length && s[pos] == '}') { pos++; return new CrgJsonNode("object", null, 0L, false, members, null); }
      HashSet<string> names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
      while (true) {
        SkipWs(s, ref pos);
        if (pos >= s.Length || s[pos] != '"') { throw new FormatException("expected JSON object member name"); }
        string key = ParseString(s, ref pos);
        if (!names.Add(key)) { hasDuplicateKey = true; }
        SkipWs(s, ref pos);
        if (pos >= s.Length || s[pos] != ':') { throw new FormatException("expected ':' after JSON object member name"); }
        pos++;
        CrgJsonNode val = ParseValue(s, ref pos, depth + 1, ref hasDuplicateKey);
        if (!members.ContainsKey(key)) { members.Add(key, val); }
        SkipWs(s, ref pos);
        if (pos >= s.Length) { throw new FormatException("unterminated JSON object"); }
        if (s[pos] == '}') { pos++; return new CrgJsonNode("object", null, 0L, false, members, null); }
        if (s[pos] != ',') { throw new FormatException("expected ',' or '}' in JSON object"); }
        pos++;
      }
    }

    static CrgJsonNode ParseArray(string s, ref int pos, int depth, ref bool hasDuplicateKey) {
      if (depth > 64) { throw new FormatException("JSON exceeds nesting bound"); }
      pos++;
      SkipWs(s, ref pos);
      List<CrgJsonNode> items = new List<CrgJsonNode>();
      if (pos < s.Length && s[pos] == ']') { pos++; return new CrgJsonNode("array", null, 0L, false, null, items); }
      while (true) {
        items.Add(ParseValue(s, ref pos, depth + 1, ref hasDuplicateKey));
        SkipWs(s, ref pos);
        if (pos >= s.Length) { throw new FormatException("unterminated JSON array"); }
        if (s[pos] == ']') { pos++; return new CrgJsonNode("array", null, 0L, false, null, items); }
        if (s[pos] != ',') { throw new FormatException("expected ',' or ']' in JSON array"); }
        pos++;
      }
    }

    static string ParseString(string s, ref int pos) {
      pos++;
      StringBuilder sb = new StringBuilder();
      while (pos < s.Length) {
        char c = s[pos++];
        if (c == '"') { return sb.ToString(); }
        if (c < 0x20) { throw new FormatException("unescaped control character in JSON string"); }
        if (c == '\\') {
          if (pos >= s.Length) { throw new FormatException("unterminated JSON escape"); }
          char esc = s[pos++];
          switch (esc) {
            case '"': sb.Append('"'); break;
            case '\\': sb.Append('\\'); break;
            case '/': sb.Append('/'); break;
            case 'b': sb.Append('\b'); break;
            case 'f': sb.Append('\f'); break;
            case 'n': sb.Append('\n'); break;
            case 'r': sb.Append('\r'); break;
            case 't': sb.Append('\t'); break;
            case 'u':
              if (pos + 4 > s.Length) { throw new FormatException("incomplete JSON unicode escape"); }
              int code = 0;
              for (int k = 0; k < 4; k++) {
                char h = s[pos++];
                int d = (h >= '0' && h <= '9') ? (h - '0')
                      : (h >= 'a' && h <= 'f') ? (h - 'a' + 10)
                      : (h >= 'A' && h <= 'F') ? (h - 'A' + 10) : -1;
                if (d < 0) { throw new FormatException("invalid hex digit in JSON unicode escape"); }
                code = (code << 4) | d;
              }
              sb.Append((char)code);
              break;
            default: throw new FormatException("invalid JSON escape sequence");
          }
        } else {
          sb.Append(c);
        }
      }
      throw new FormatException("unterminated JSON string");
    }

    static void ExpectLiteral(string s, ref int pos, string lit) {
      if (pos + lit.Length > s.Length || String.CompareOrdinal(s, pos, lit, 0, lit.Length) != 0) {
        throw new FormatException("invalid JSON literal");
      }
      pos += lit.Length;
    }

    static CrgJsonNode ParseNumber(string s, ref int pos) {
      int start = pos;
      bool hasFracOrExp = false;
      if (s[pos] == '-') { pos++; }
      if (pos >= s.Length) { throw new FormatException("invalid JSON number"); }
      if (s[pos] == '0') { pos++; }
      else if (s[pos] >= '1' && s[pos] <= '9') { while (pos < s.Length && s[pos] >= '0' && s[pos] <= '9') { pos++; } }
      else { throw new FormatException("invalid JSON number"); }
      if (pos < s.Length && s[pos] == '.') {
        hasFracOrExp = true;
        pos++;
        if (pos >= s.Length || s[pos] < '0' || s[pos] > '9') { throw new FormatException("invalid JSON fraction"); }
        while (pos < s.Length && s[pos] >= '0' && s[pos] <= '9') { pos++; }
      }
      if (pos < s.Length && (s[pos] == 'e' || s[pos] == 'E')) {
        hasFracOrExp = true;
        pos++;
        if (pos < s.Length && (s[pos] == '+' || s[pos] == '-')) { pos++; }
        if (pos >= s.Length || s[pos] < '0' || s[pos] > '9') { throw new FormatException("invalid JSON exponent"); }
        while (pos < s.Length && s[pos] >= '0' && s[pos] <= '9') { pos++; }
      }
      if (!hasFracOrExp) {
        string token = s.Substring(start, pos - start);
        long parsedInt;
        if (Int64.TryParse(token, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out parsedInt)) {
          return new CrgJsonNode("integer", null, parsedInt, false, null, null);
        }
      }
      return new CrgJsonNode("float", null, 0L, false, null, null);
    }

    static string ExtendedPath(string path) {
      if (String.IsNullOrEmpty(path)) { throw new ArgumentException("path is empty"); }
      if (path.StartsWith(@"\\?\", StringComparison.Ordinal)) { return path; }
      if (path.Length >= 3 && Char.IsLetter(path[0]) && path[1] == ':' && path[2] == '\\') {
        return @"\\?\" + path;
      }
      throw new ArgumentException("path must be a canonical absolute local drive path");
    }

    static SafeFileHandle OpenOrdinaryPinned(string path, out long length) {
      // FILE_FLAG_OPEN_REPARSE_POINT (0x00200000) opens the reparse point itself
      // so the handle-attribute check below rejects symlinks and reparse points
      // instead of following them; share=FILE_SHARE_READ (1) coexists with parent
      // custody while denying writes.
      SafeFileHandle handle = CreateFileW(ExtendedPath(path), 0x80000000u, 1u, IntPtr.Zero, 3u, 0x00200000u, IntPtr.Zero);
      if (handle == null || handle.IsInvalid) {
        int err = Marshal.GetLastWin32Error();
        if (handle != null) { handle.Dispose(); }
        throw new IOException("pinned read open failed (Win32 error " + err + ")");
      }
      BY_HANDLE_FILE_INFORMATION info;
      if (!GetFileInformationByHandle(handle, out info)) {
        int err = Marshal.GetLastWin32Error();
        handle.Dispose();
        throw new IOException("pinned read handle metadata failed (Win32 error " + err + ")");
      }
      const uint kDir = 0x10u;
      const uint kReparse = 0x400u;
      if ((info.FileAttributes & (kDir | kReparse)) != 0 || info.NumberOfLinks != 1u) {
        handle.Dispose();
        throw new IOException("target is not an ordinary single-link non-reparse file");
      }
      length = ((long)info.FileSizeHigh << 32) | (long)info.FileSizeLow;
      return handle;
    }

    static bool IsLowerHex64(string s) {
      if (s == null || s.Length != 64) { return false; }
      for (int i = 0; i < 64; i++) {
        char c = s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) { return false; }
      }
      return true;
    }

    static bool TryParseCanonicalNonNegativeInt64(string token, long maxValue, out long value) {
      value = 0L;
      if (String.IsNullOrEmpty(token)) { return false; }
      if (token.Length > 1 && token[0] == '0') { return false; }
      for (int i = 0; i < token.Length; i++) {
        if (token[i] < '0' || token[i] > '9') { return false; }
      }
      if (!Int64.TryParse(token, NumberStyles.None, CultureInfo.InvariantCulture, out value)) { return false; }
      return value >= 0L && value <= maxValue;
    }

    static void ValidateInventoryRelativePath(string p, string rootFull, int maxPathLength, out string fullPath, out string[] parts) {
      if (String.IsNullOrEmpty(p) || p.Length > maxPathLength || p[0] == '/' || p[p.Length - 1] == '/' ||
          p.IndexOf('\\') >= 0 || p.IndexOf("//", StringComparison.Ordinal) >= 0) {
        throw new IOException("snapshot inventory contains an invalid relative path");
      }
      for (int i = 0; i < p.Length; i++) {
        char c = p[i];
        if (c <= 0x1F || c == 0x7F) {
          throw new IOException("snapshot inventory path contains a prohibited control character");
        }
      }
      parts = p.Split('/');
      for (int i = 0; i < parts.Length; i++) {
        string part = parts[i];
        if (part.Length == 0 || String.Equals(part, ".", StringComparison.Ordinal) || String.Equals(part, "..", StringComparison.Ordinal)) {
          throw new IOException("snapshot inventory contains a prohibited path component");
        }
      }
      if (String.Equals(parts[0], ".agents", StringComparison.OrdinalIgnoreCase)) {
        throw new IOException("snapshot inventory cannot include .agents harness paths");
      }
      fullPath = Path.Combine(rootFull, p.Replace('/', '\\'));
      if (fullPath.Length > maxPathLength) {
        throw new IOException("snapshot inventory entry exceeds Windows extended path bound");
      }
    }

    static void AddDirectoryPrefixes(string[] parts, int count, HashSet<string> dirPrefixes, Dictionary<string, string> dirCaseMap) {
      if (count <= 0) { return; }
      StringBuilder sb = new StringBuilder();
      for (int i = 0; i < count; i++) {
        if (i > 0) { sb.Append('/'); }
        sb.Append(parts[i]);
        string prefix = sb.ToString();
        string existing;
        if (dirCaseMap.TryGetValue(prefix, out existing)) {
          if (!String.Equals(existing, prefix, StringComparison.Ordinal)) {
            throw new IOException("snapshot inventory contains case-aliased directory prefixes");
          }
        } else {
          dirCaseMap.Add(prefix, prefix);
        }
        dirPrefixes.Add(prefix);
      }
    }

    public static CrgLoadedInventory LoadInventory(string inventoryPath, string expectedSha256, string expectedRootFull, long maxEntryBytes, int maxPathLength, long maxInventoryBytes) {
      const int kMaxLineBytes = 131072;
      long length;
      SafeFileHandle handle = OpenOrdinaryPinned(inventoryPath, out length);
      try {
        if (length <= 0L || length > maxInventoryBytes) {
          throw new IOException("snapshot inventory is empty or exceeds the bounded size limit");
        }
        UTF8Encoding utf8Strict = new UTF8Encoding(false, true);
        List<CrgInventoryEntry> entries = new List<CrgInventoryEntry>();
        Dictionary<string, CrgInventoryEntry> byPath = new Dictionary<string, CrgInventoryEntry>(StringComparer.Ordinal);
        HashSet<string> fileCaseSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        HashSet<string> explicitDirCaseSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        HashSet<string> dirPrefixes = new HashSet<string>(StringComparer.Ordinal);
        Dictionary<string, string> dirCaseMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        string prevFilePath = null;
        string prevDirPath = null;
        bool inDirSection = false;
        long lineNumber = 0L;

        using (FileStream fs = new FileStream(handle, FileAccess.Read)) {
          handle = null;
          byte[] buf = new byte[65536];
          using (SHA256 sha = SHA256.Create())
          using (MemoryStream lineBuf = new MemoryStream(512)) {
            long totalRead = 0L;
            while (totalRead < length) {
              int toRead = (int)Math.Min((long)buf.Length, length - totalRead);
              int n = fs.Read(buf, 0, toRead);
              if (n <= 0) { throw new IOException("snapshot inventory truncated before expected EOF"); }
              sha.TransformBlock(buf, 0, n, null, 0);
              for (int i = 0; i < n; i++) {
                byte b = buf[i];
                if (b == 10) {
                  lineNumber++;
                  string line = utf8Strict.GetString(lineBuf.GetBuffer(), 0, (int)lineBuf.Length);
                  lineBuf.SetLength(0);
                  if (lineNumber == 1L) {
                    if (!String.Equals(line, "crg-gemini-snapshot-inventory v1", StringComparison.Ordinal)) {
                      throw new IOException("snapshot inventory header is invalid");
                    }
                  } else if (lineNumber == 2L) {
                    if (!line.StartsWith("root ", StringComparison.Ordinal) ||
                        !String.Equals(line.Substring(5), expectedRootFull, StringComparison.OrdinalIgnoreCase)) {
                      throw new IOException("snapshot inventory root differs from the pinned review root");
                    }
                  } else if (line.StartsWith("file ", StringComparison.Ordinal)) {
                    if (inDirSection) {
                      throw new IOException("snapshot inventory file records must precede directory records");
                    }
                    int sp1 = line.IndexOf(' ', 5);
                    if (sp1 <= 5 || (sp1 + 66) >= line.Length || line[sp1 + 65] != ' ') {
                      throw new IOException("snapshot inventory file record has invalid grammar");
                    }
                    long entryLen;
                    if (!TryParseCanonicalNonNegativeInt64(line.Substring(5, sp1 - 5), maxEntryBytes, out entryLen)) {
                      throw new IOException("snapshot inventory file record has an invalid length");
                    }
                    string entrySha = line.Substring(sp1 + 1, 64);
                    if (!IsLowerHex64(entrySha)) {
                      throw new IOException("snapshot inventory file record has an invalid digest");
                    }
                    string relPath = line.Substring(sp1 + 66);
                    string fullPath;
                    string[] parts;
                    ValidateInventoryRelativePath(relPath, expectedRootFull, maxPathLength, out fullPath, out parts);
                    if (prevFilePath != null && StringComparer.Ordinal.Compare(prevFilePath, relPath) >= 0) {
                      throw new IOException("snapshot inventory file records must be strictly ordered by ordinal path");
                    }
                    prevFilePath = relPath;
                    if (!fileCaseSet.Add(relPath)) {
                      throw new IOException("snapshot inventory contains duplicate or case-aliased file paths");
                    }
                    CrgInventoryEntry rec = new CrgInventoryEntry(relPath, fullPath, entryLen, entrySha);
                    entries.Add(rec);
                    byPath.Add(relPath, rec);
                    AddDirectoryPrefixes(parts, parts.Length - 1, dirPrefixes, dirCaseMap);
                  } else if (line.StartsWith("dir ", StringComparison.Ordinal)) {
                    inDirSection = true;
                    string relDir = line.Substring(4);
                    string fullDir;
                    string[] parts;
                    ValidateInventoryRelativePath(relDir, expectedRootFull, maxPathLength, out fullDir, out parts);
                    if (prevDirPath != null && StringComparer.Ordinal.Compare(prevDirPath, relDir) >= 0) {
                      throw new IOException("snapshot inventory directory records must be strictly ordered by ordinal path");
                    }
                    prevDirPath = relDir;
                    if (!explicitDirCaseSet.Add(relDir)) {
                      throw new IOException("snapshot inventory contains duplicate or case-aliased directory paths");
                    }
                    AddDirectoryPrefixes(parts, parts.Length, dirPrefixes, dirCaseMap);
                  } else {
                    throw new IOException("snapshot inventory contains an unrecognized record");
                  }
                } else {
                  if (b < 32 || b == 127) {
                    throw new IOException("snapshot inventory contains a prohibited control byte");
                  }
                  if (lineBuf.Length >= kMaxLineBytes) {
                    throw new IOException("snapshot inventory record exceeds line bound");
                  }
                  lineBuf.WriteByte(b);
                }
              }
              totalRead += n;
            }
            if (fs.ReadByte() != -1) { throw new IOException("snapshot inventory grew during read"); }
            if (lineBuf.Length != 0 || lineNumber < 2L) {
              throw new IOException("snapshot inventory is incomplete or missing its final LF");
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            string actualSha = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
            if (!String.Equals(actualSha, expectedSha256, StringComparison.Ordinal)) {
              throw new IOException("snapshot inventory digest differs from the pinned digest");
            }
          }
        }
        foreach (string dp in dirPrefixes) {
          if (fileCaseSet.Contains(dp)) {
            throw new IOException("snapshot inventory contains a file/directory path collision");
          }
        }
        return new CrgLoadedInventory(entries.ToArray(), byPath, dirPrefixes);
      } finally {
        if (handle != null) { handle.Dispose(); }
      }
    }

    public static PinnedTextFile OpenAndIndex(string path, long expectedLength, string expectedSha256) {
      long length;
      SafeFileHandle handle = OpenOrdinaryPinned(path, out length);
      FileStream fs = null;
      bool keepOpen = false;
      try {
        if (length != expectedLength) {
          throw new IOException("snapshot entry length differs from pinned length");
        }
        fs = new FileStream(handle, FileAccess.Read);
        handle = null;

        byte[] buf = new byte[65536];
        char[] chars = new char[65544];
        Decoder decoder = new UTF8Encoding(false, true).GetDecoder();
        List<long> checkpoints = new List<long>();

        bool isText = true;
        string nonTextReason = null;
        long totalRead = 0;
        byte[] bomPrefix = new byte[3];
        int bomCount = 0;
        bool bomChecked = false;
        bool hasBom = false;
        long contentStart = 0;
        long curLineStart = 0;
        int lineCount = 0;
        bool prevWasCr = false;
        bool anyAfterLastLf = false;
        long lfOnly = 0;
        long crLf = 0;
        long bareCr = 0;

        using (SHA256 sha = SHA256.Create()) {
          while (totalRead < expectedLength) {
            int toRead = (int)Math.Min((long)buf.Length, expectedLength - totalRead);
            int n = fs.Read(buf, 0, toRead);
            if (n <= 0) { throw new IOException("snapshot entry truncated before pinned length"); }
            sha.TransformBlock(buf, 0, n, null, 0);

            int idx = 0;
            if (!bomChecked) {
              while (idx < n && bomCount < 3) {
                bomPrefix[bomCount++] = buf[idx++];
              }
              if (bomCount == 3 || (totalRead + n) == expectedLength) {
                bomChecked = true;
                hasBom = (bomCount == 3 && bomPrefix[0] == 239 && bomPrefix[1] == 187 && bomPrefix[2] == 191);
                if (hasBom) {
                  contentStart = 3;
                  curLineStart = 3;
                } else {
                  contentStart = 0;
                  curLineStart = 0;
                  ProcessSlice(bomPrefix, 0, bomCount, 0L, (totalRead + n == expectedLength && idx == n),
                    ref isText, ref nonTextReason, decoder, chars, checkpoints, ref curLineStart, ref lineCount,
                    ref prevWasCr, ref anyAfterLastLf, ref lfOnly, ref crLf, ref bareCr);
                }
              }
            }
            if (bomChecked && idx < n) {
              long sliceAbsOffset = totalRead + idx;
              ProcessSlice(buf, idx, n - idx, sliceAbsOffset, (totalRead + n == expectedLength),
                ref isText, ref nonTextReason, decoder, chars, checkpoints, ref curLineStart, ref lineCount,
                ref prevWasCr, ref anyAfterLastLf, ref lfOnly, ref crLf, ref bareCr);
            }
            totalRead += n;
          }
          if (fs.ReadByte() != -1) { throw new IOException("snapshot entry grew past pinned length"); }
          sha.TransformFinalBlock(new byte[0], 0, 0);
          string actualSha = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
          if (!String.Equals(actualSha, expectedSha256, StringComparison.Ordinal)) {
            throw new IOException("snapshot entry digest differs from pinned digest");
          }
        }

        if (isText) {
          if (prevWasCr) { bareCr++; }
          if (anyAfterLastLf) {
            if ((lineCount % PinnedTextFile.CheckpointStride) == 0) { checkpoints.Add(curLineStart); }
            lineCount++;
          }
        }
        bool endsWithNewline = isText && lineCount > 0 && !anyAfterLastLf;

        PinnedTextFile result = new PinnedTextFile(
          fs, expectedLength, contentStart,
          isText ? checkpoints.ToArray() : new long[0],
          isText ? lineCount : 0,
          isText, nonTextReason, hasBom, lfOnly, crLf, bareCr, endsWithNewline);
        keepOpen = true;
        return result;
      } finally {
        if (!keepOpen) {
          if (fs != null) { fs.Dispose(); }
          if (handle != null) { handle.Dispose(); }
        }
      }
    }

    static void ProcessSlice(byte[] buf, int offset, int count, long absOffset, bool isFinal,
      ref bool isText, ref string nonTextReason, Decoder decoder, char[] chars,
      List<long> checkpoints, ref long curLineStart, ref int lineCount,
      ref bool prevWasCr, ref bool anyAfterLastLf, ref long lfOnly, ref long crLf, ref long bareCr) {
      if (!isText || count <= 0) { return; }
      for (int i = 0; i < count; i++) {
        byte b = buf[offset + i];
        if (b == 0) {
          isText = false;
          nonTextReason = "contains NUL bytes and cannot be read as UTF-8 text";
          return;
        }
        long absPos = absOffset + i;
        if (b == 10) {
          if (prevWasCr) { crLf++; } else { lfOnly++; }
          if ((lineCount % PinnedTextFile.CheckpointStride) == 0) { checkpoints.Add(curLineStart); }
          lineCount++;
          curLineStart = absPos + 1;
          prevWasCr = false;
          anyAfterLastLf = false;
        } else {
          if (prevWasCr) { bareCr++; }
          prevWasCr = (b == 13);
          anyAfterLastLf = true;
        }
      }
      try {
        int bytePos = offset;
        int byteRem = count;
        while (byteRem > 0 || isFinal) {
          int bytesUsed, charsUsed;
          bool completed;
          decoder.Convert(buf, bytePos, byteRem, chars, 0, chars.Length, isFinal, out bytesUsed, out charsUsed, out completed);
          bytePos += bytesUsed;
          byteRem -= bytesUsed;
          if (byteRem == 0 && (!isFinal || completed)) { break; }
        }
      } catch (DecoderFallbackException) {
        isText = false;
        nonTextReason = "is not valid UTF-8 text";
      }
    }
  }
}
'@
}

$utf8Strict = [Text.UTF8Encoding]::new($false, $true)
$utf8Out = [Text.UTF8Encoding]::new($false, $false)

function ConvertFrom-CrgMcpStrictJsonObject {
  param([string]$Text)
  return [CrgGeminiMcp.PinnedReadV6]::ParseStrictObject($Text)
}

function Get-CrgMcpField {
  param([object]$Object, [string]$Name)
  if ($null -eq $Object -or -not [string]::Equals($Object.Kind, 'object', [StringComparison]::Ordinal)) {
    return [pscustomobject]@{ Present = $false; Node = $null }
  }
  $child = $null
  if ($Object.TryGetField($Name, [ref]$child)) {
    return [pscustomobject]@{ Present = $true; Node = $child }
  }
  return [pscustomobject]@{ Present = $false; Node = $null }
}

function Get-CrgMcpStrictString {
  param([object]$Arguments, [string]$Name, [switch]$Required, [int]$MaxLength = 32767, [switch]$AllowTab)
  $field = Get-CrgMcpField -Object $Arguments -Name $Name
  if (-not $field.Present) {
    if ($Required) { throw "missing required string argument '$Name'" }
    return $null
  }
  $node = $field.Node
  if ($null -eq $node -or -not [string]::Equals($node.Kind, 'string', [StringComparison]::Ordinal)) {
    throw "argument '$Name' must be a JSON string"
  }
  $val = [string]$node.StringValue
  $ctrlPattern = if ($AllowTab) { '[\x00-\x08\x0a-\x1f\x7f]' } else { '[\x00-\x1f\x7f]' }
  if ($val.Length -gt $MaxLength -or $val -match $ctrlPattern) { throw "argument '$Name' exceeds length bound or contains control characters" }
  if ($Required -and $val.Length -eq 0) { throw "argument '$Name' must be nonempty" }
  return $val
}

function Get-CrgMcpStrictBool {
  param([object]$Arguments, [string]$Name, [bool]$Default)
  $field = Get-CrgMcpField -Object $Arguments -Name $Name
  if (-not $field.Present) { return $Default }
  if ($null -eq $field.Node -or -not [string]::Equals($field.Node.Kind, 'bool', [StringComparison]::Ordinal)) {
    throw "argument '$Name' must be a JSON boolean"
  }
  return [bool]$field.Node.BoolValue
}

function Get-CrgMcpStrictInt {
  param([object]$Arguments, [string]$Name, [int]$Default, [int]$Min, [int]$Max)
  $field = Get-CrgMcpField -Object $Arguments -Name $Name
  if (-not $field.Present) { return $Default }
  if ($null -eq $field.Node -or -not [string]::Equals($field.Node.Kind, 'integer', [StringComparison]::Ordinal)) {
    throw "argument '$Name' must be an exact JSON integer"
  }
  [long]$num = [long]$field.Node.IntValue
  if ($num -lt [long]$Min -or $num -gt [long]$Max) { throw "argument '$Name' must be between $Min and $Max" }
  return [int]$num
}

function ConvertFrom-CrgMcpRequestIdNode {
  param([object]$Node)
  # MCP RequestId is strictly a JSON string or exact integer (null and floats
  # are rejected; absent id is handled separately as a JSON-RPC notification).
  if ($null -eq $Node) { return [pscustomobject]@{ Valid = $false; Value = $null } }
  if ([string]::Equals($Node.Kind, 'string', [StringComparison]::Ordinal)) {
    return [pscustomobject]@{ Valid = $true; Value = [string]$Node.StringValue }
  }
  if ([string]::Equals($Node.Kind, 'integer', [StringComparison]::Ordinal)) {
    return [pscustomobject]@{ Valid = $true; Value = [long]$Node.IntValue }
  }
  return [pscustomobject]@{ Valid = $false; Value = $null }
}

function Import-CrgMcpInventory {
  param([string]$RootFull, [string]$InventoryPath, [string]$InventorySha256)
  return [CrgGeminiMcp.PinnedReadV6]::LoadInventory(
    $InventoryPath,
    $InventorySha256,
    $RootFull,
    [long]$script:CrgMcpMaxEntryBytes,
    $script:CrgMcpMaxPathLength,
    [long]$script:CrgMcpMaxInventoryBytes
  )
}

$invLoaded = Import-CrgMcpInventory -RootFull $rootFull -InventoryPath $InventoryPath -InventorySha256 $InventorySha256
$inventoryEntries = $invLoaded.Entries
$inventoryByPath = $invLoaded.ByPath
$dirPrefixes = $invLoaded.DirPrefixes
$invLoaded = $null

# LRU cache of verified, handle-pinned sparse text indexes bounded by both
# open-handle count and total retained index/buffer memory.
$script:CrgMcpMaxOpenFiles = 32
$script:CrgMcpMaxCacheBytes = 16777216L
$script:CrgMcpCacheBytes = 0L
$script:CrgMcpOpenCache = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
$script:CrgMcpOpenOrder = [System.Collections.Generic.List[string]]::new()

function Get-CrgMcpPinnedTextFile {
  param([object]$Entry)
  if ($script:CrgMcpOpenCache.ContainsKey($Entry.Path)) {
    [void]$script:CrgMcpOpenOrder.Remove($Entry.Path)
    $script:CrgMcpOpenOrder.Add($Entry.Path)
    return $script:CrgMcpOpenCache[$Entry.Path]
  }
  $indexed = [CrgGeminiMcp.PinnedReadV6]::OpenAndIndex($Entry.FullPath, $Entry.Length, $Entry.Sha256)
  while ($script:CrgMcpOpenOrder.Count -gt 0 -and
      ($script:CrgMcpOpenOrder.Count -ge $script:CrgMcpMaxOpenFiles -or
       ($script:CrgMcpCacheBytes + $indexed.EstimatedMemoryBytes) -gt $script:CrgMcpMaxCacheBytes)) {
    $evictKey = $script:CrgMcpOpenOrder[0]
    $script:CrgMcpOpenOrder.RemoveAt(0)
    $evictVal = $script:CrgMcpOpenCache[$evictKey]
    [void]$script:CrgMcpOpenCache.Remove($evictKey)
    if ($null -ne $evictVal) {
      $script:CrgMcpCacheBytes -= $evictVal.EstimatedMemoryBytes
      $evictVal.Dispose()
    }
  }
  $script:CrgMcpOpenCache.Add($Entry.Path, $indexed)
  $script:CrgMcpOpenOrder.Add($Entry.Path)
  $script:CrgMcpCacheBytes += $indexed.EstimatedMemoryBytes
  return $indexed
}

function Close-CrgMcpOpenCache {
  $firstError = $null
  foreach ($val in @($script:CrgMcpOpenCache.Values)) {
    if ($null -ne $val) {
      try { $val.Dispose() } catch { if ($null -eq $firstError) { $firstError = $_.Exception } }
    }
  }
  $script:CrgMcpOpenCache.Clear()
  $script:CrgMcpOpenOrder.Clear()
  $script:CrgMcpCacheBytes = 0L
  if ($null -ne $firstError) { throw $firstError }
}

function Format-CrgMcpFileMetadata {
  param([object]$File)
  $bom = if ($File.HasUtf8Bom) { 'utf8' } else { 'none' }
  $eol = if ($File.CrLfCount -gt 0 -and $File.LfOnlyCount -gt 0) { 'mixed' }
    elseif ($File.CrLfCount -gt 0) { 'crlf' }
    elseif ($File.LfOnlyCount -gt 0) { 'lf' }
    else { 'none' }
  $fin = if ($File.EndsWithNewline) { 'yes' } else { 'no' }
  return "[format: bytes=$($File.ByteLength), bom=$bom, eol=$eol (lf=$($File.LfOnlyCount) crlf=$($File.CrLfCount) bareCr=$($File.BareCrCount)), finalNewline=$fin]"
}

function Normalize-CrgMcpRelativePath {
  param([AllowNull()][string]$RawPath, [switch]$AllowEmpty)
  if ([string]::IsNullOrEmpty($RawPath)) {
    if ($AllowEmpty) { return '' }
    throw 'path must be nonempty'
  }
  # Preserve literal filename characters including Unicode whitespace such as
  # U+00A0; normalize only documented path-separator and leading ./ syntax.
  if ($RawPath.StartsWith('\\', [StringComparison]::Ordinal) -or $RawPath.StartsWith('//', [StringComparison]::Ordinal) -or
      $RawPath.StartsWith('/', [StringComparison]::Ordinal) -or $RawPath.StartsWith('\', [StringComparison]::Ordinal) -or
      $RawPath -cmatch '\A[A-Za-z]:') {
    throw 'path must be relative to the review snapshot root'
  }
  $norm = $RawPath.Replace('\', '/')
  if ($norm.Contains('//')) {
    throw 'path contains invalid or traversal components'
  }
  if (-not $AllowEmpty -and $norm.EndsWith('/', [StringComparison]::Ordinal)) {
    throw 'file path cannot end with a path separator'
  }
  while ($norm.StartsWith('./', [StringComparison]::Ordinal)) { $norm = $norm.Substring(2) }
  if ($norm.Length -eq 0 -or [string]::Equals($norm, '.', [StringComparison]::Ordinal)) {
    if ($AllowEmpty) { return '' }
    throw 'path must name a file inside the review snapshot'
  }
  if ($AllowEmpty) { $norm = $norm.TrimEnd('/') }
  foreach ($seg in @($norm.Split([char]'/'))) {
    if ($seg.Length -eq 0 -or [string]::Equals($seg, '.', [StringComparison]::Ordinal) -or [string]::Equals($seg, '..', [StringComparison]::Ordinal)) {
      throw 'path contains invalid or traversal components'
    }
  }
  if ([string]::Equals($norm, '.agents', [StringComparison]::OrdinalIgnoreCase) -or
      $norm.StartsWith('.agents/', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'harness paths are prohibited during review'
  }
  return $norm
}

function ConvertTo-CrgMcpGlobRegex {
  param([AllowNull()][string]$Glob)
  if ([string]::IsNullOrEmpty($Glob)) { return $null }
  $norm = $Glob.Replace('\', '/')
  $sb = [Text.StringBuilder]::new('\A')
  $i = 0
  while ($i -lt $norm.Length) {
    [char]$ch = $norm[$i]
    [int]$code = [int]$ch
    if ($code -eq 42) {
      if (($i + 1) -lt $norm.Length -and [int][char]$norm[$i + 1] -eq 42) {
        $atSegStart = ($i -eq 0) -or ([int][char]$norm[$i - 1] -eq 47)
        if (($i + 2) -lt $norm.Length -and [int][char]$norm[$i + 2] -eq 47) {
          # Match zero or more complete directory components on a segment boundary
          # so **/foo cannot match barfoo.
          if ($atSegStart) { [void]$sb.Append('(?:.+/)?') }
          else { [void]$sb.Append('.*/') }
          $i += 3
          continue
        }
        [void]$sb.Append('.*')
        $i += 2
        continue
      }
      [void]$sb.Append('[^/]*')
    } elseif ($code -eq 63) {
      [void]$sb.Append('[^/]')
    } else {
      [void]$sb.Append([regex]::Escape([string]$ch))
    }
    $i++
  }
  [void]$sb.Append('\z')
  return [regex]::new($sb.ToString(), ([Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant), [TimeSpan]::FromSeconds(1))
}

function Test-CrgMcpGlobMatch {
  param([AllowNull()][regex]$Regex, [string]$RelativePath, [bool]$MatchFileNameOnly)
  if ($null -eq $Regex) { return $true }
  $target = if ($MatchFileNameOnly) {
    $slash = $RelativePath.LastIndexOf([char]'/')
    if ($slash -ge 0) { $RelativePath.Substring($slash + 1) } else { $RelativePath }
  } else { $RelativePath }
  return $Regex.IsMatch($target)
}

function Test-CrgMcpInSubPath {
  param([string]$EntryPath, [string]$SubPath, [bool]$SubPathIsFile)
  if ($SubPath.Length -eq 0) { return $true }
  if ($SubPathIsFile) { return [string]::Equals($EntryPath, $SubPath, [StringComparison]::Ordinal) }
  return $EntryPath.StartsWith(($SubPath + '/'), [StringComparison]::Ordinal)
}

function Assert-CrgMcpValidSubPath {
  param([string]$SubPath)
  if ($SubPath.Length -eq 0) { return $false }
  if ($inventoryByPath.ContainsKey($SubPath)) { return $true }
  if ($dirPrefixes.Contains($SubPath)) { return $false }
  throw "subPath '$SubPath' is not present in the validated snapshot inventory"
}

function Read-CrgMcpReadFileArgs {
  param([object]$Arguments)
  $rawPath = Get-CrgMcpStrictString -Arguments $Arguments -Name 'path' -Required -MaxLength $script:CrgMcpMaxPathLength
  $rel = Normalize-CrgMcpRelativePath -RawPath $rawPath
  $rawOffField = Get-CrgMcpField -Object $Arguments -Name 'rawOffset'
  $rawLenField = Get-CrgMcpField -Object $Arguments -Name 'rawLength'
  $startField = Get-CrgMcpField -Object $Arguments -Name 'startLine'
  $endField = Get-CrgMcpField -Object $Arguments -Name 'endLine'
  $charField = Get-CrgMcpField -Object $Arguments -Name 'charOffset'
  $isRawMode = $rawOffField.Present -or $rawLenField.Present
  if ($isRawMode) {
    if ($startField.Present -or $endField.Present -or $charField.Present) {
      throw 'cannot combine rawOffset/rawLength with startLine/endLine/charOffset'
    }
    $rawOffset = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'rawOffset' -Default 0 -Min 0 -Max $script:CrgMcpMaxEntryBytes
    $rawLength = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'rawLength' -Default 4096 -Min 1 -Max $script:CrgMcpMaxRawReadBytes
    return [pscustomobject]@{ Rel = $rel; IsRawMode = $true; RawOffset = $rawOffset; RawLength = $rawLength; StartLine = 1; EndLine = 1; CharOffset = 0 }
  }
  $startLine = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'startLine' -Default 1 -Min 1 -Max ([int]::MaxValue)
  $defaultEnd = if ($startLine -gt ([int]::MaxValue - 399)) { [int]::MaxValue } else { $startLine + 399 }
  $endLine = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'endLine' -Default $defaultEnd -Min $startLine -Max ([int]::MaxValue)
  $charOffset = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'charOffset' -Default 0 -Min 0 -Max ([int]::MaxValue)
  return [pscustomobject]@{ Rel = $rel; IsRawMode = $false; RawOffset = 0; RawLength = 0; StartLine = $startLine; EndLine = $endLine; CharOffset = $charOffset }
}

function Invoke-CrgMcpReadFile {
  param([object]$ValidatedArgs)
  $rel = $ValidatedArgs.Rel
  if (-not $inventoryByPath.ContainsKey($rel)) {
    if ($dirPrefixes.Contains($rel)) {
      throw "path '$rel' is a directory, not a file (use list_files or grep_files with subPath)"
    }
    throw "path '$rel' is not present in the validated snapshot inventory"
  }
  $entry = $inventoryByPath[$rel]
  $file = Get-CrgMcpPinnedTextFile -Entry $entry

  if ($ValidatedArgs.IsRawMode) {
    $rawOffset = $ValidatedArgs.RawOffset
    $rawLength = $ValidatedArgs.RawLength
    if ($rawOffset -gt $file.ByteLength) {
      return "[rawOffset $rawOffset exceeds file length $($file.ByteLength) in $rel]"
    }
    $bytes = $file.ReadRawBytes([long]$rawOffset, $rawLength)
    $meta = if ($file.IsText) { Format-CrgMcpFileMetadata -File $file } else { "[format: bytes=$($file.ByteLength), nonText=$($file.NonTextReason)]" }
    if ($bytes.Length -eq 0) {
      return ("[no raw bytes at rawOffset=$rawOffset of $($file.ByteLength) (EOF) in $rel]`n$meta")
    }
    $hex = ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    $nextOff = $rawOffset + $bytes.Length
    $status = if ($nextOff -lt $file.ByteLength) { "[showing raw bytes $rawOffset..$($nextOff - 1) of $($file.ByteLength) in $rel; resume with rawOffset=$nextOff]" }
      else { "[showing raw bytes $rawOffset..$($nextOff - 1) of $($file.ByteLength) (EOF) in $rel]" }
    return ($status + "`n" + $meta + "`n" + $hex)
  }

  $startLine = $ValidatedArgs.StartLine
  $endLine = $ValidatedArgs.EndLine
  $charOffset = $ValidatedArgs.CharOffset

  if (-not $file.IsText) { throw "file '$rel' $($file.NonTextReason) (use rawOffset/rawLength to inspect raw bytes)" }
  $metaLine = Format-CrgMcpFileMetadata -File $file
  $totalLines = $file.TotalLines
  if ($totalLines -eq 0) { return ("[empty file: $rel]`n$metaLine") }
  if ($startLine -gt $totalLines) { return ("[no lines in range $startLine..$endLine; $rel has $totalLines line(s)]`n$metaLine") }

  $actualEnd = [Math]::Min($endLine, $totalLines)
  $out = [System.Collections.Generic.List[string]]::new()
  $totalBytes = 0
  $maxBytes = 262144
  $lastShown = $startLine - 1
  $truncated = $false
  $intraLineTruncated = $false
  $resumeLine = 0
  $resumeCharOffset = 0
  $resumeLineBytes = 0L

  for ($ln = $startLine; $ln -le $actualEnd; $ln++) {
    $lineOffset = if ($ln -eq $startLine) { $charOffset } else { 0 }
    $prefix = if ($lineOffset -gt 0) { "$ln[+$lineOffset]: " } else { "$ln`: " }
    $prefixBytes = $utf8Out.GetByteCount($prefix) + 1
    $remainingBudget = $maxBytes - $totalBytes - $prefixBytes
    if ($remainingBudget -lt 4) {
      $truncated = $true
      break
    }
    $nextChar = 0; $lineBytes = 0L; $lineCut = $false; $pastEnd = $false
    $slice = $file.ReadLineSlice(($ln - 1), $lineOffset, $remainingBudget, [ref]$nextChar, [ref]$lineBytes, [ref]$lineCut, [ref]$pastEnd)
    if ($ln -eq $startLine -and $pastEnd) {
      return ("[charOffset $lineOffset is at or beyond end of line $ln ($lineBytes byte(s)) in $rel; totalLines=$totalLines]`n$metaLine")
    }
    if ($lineCut) {
      if ($out.Count -eq 0) {
        $out.Add($prefix + $slice)
        $lastShown = $ln
        $intraLineTruncated = $true
        $resumeLine = $ln
        $resumeCharOffset = $nextChar
        $resumeLineBytes = $lineBytes
      } else {
        $truncated = $true
      }
      break
    }
    $formatted = $prefix + $slice
    $out.Add($formatted)
    $totalBytes += $utf8Out.GetByteCount($formatted) + 1
    $lastShown = $ln
  }

  # Emit the range/status and format headers BEFORE untrusted file content so
  # candidate bytes cannot forge range metadata and stream log caps cannot clip it.
  $charTag = if ($charOffset -gt 0) { " (startCharOffset=$charOffset)" } else { '' }
  $headerLine = if ($intraLineTruncated) {
    "[line $resumeLine truncated at 256 KiB output bound; charRange=$charOffset..$resumeCharOffset; resume with startLine=$resumeLine, charOffset=$resumeCharOffset (lineBytes=$resumeLineBytes, totalLines=$totalLines) in $rel]"
  } elseif ($truncated) {
    "[truncated at 256 KiB output bound; showed lines $startLine..$lastShown of $totalLines$charTag in $rel; resume with startLine=$($lastShown + 1)]"
  } elseif ($lastShown -lt $totalLines) {
    "[showing lines $startLine..$lastShown of $totalLines$charTag in $rel]"
  } else {
    "[showing lines $startLine..$lastShown of $totalLines$charTag (EOF) in $rel]"
  }
  return ($headerLine + "`n" + $metaLine + "`n" + ($out.ToArray() -join "`n"))
}

function Read-CrgMcpGrepFilesArgs {
  param([object]$Arguments)
  $pattern = Get-CrgMcpStrictString -Arguments $Arguments -Name 'pattern' -Required -MaxLength 512 -AllowTab
  $subRaw = Get-CrgMcpStrictString -Arguments $Arguments -Name 'subPath' -MaxLength $script:CrgMcpMaxPathLength
  $globRaw = Get-CrgMcpStrictString -Arguments $Arguments -Name 'glob' -MaxLength 4096
  $caseSensitive = Get-CrgMcpStrictBool -Arguments $Arguments -Name 'caseSensitive' -Default $true
  $literal = Get-CrgMcpStrictBool -Arguments $Arguments -Name 'literal' -Default $false
  $maxMatches = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'maxMatches' -Default 200 -Min 1 -Max 500
  $subPath = Normalize-CrgMcpRelativePath -RawPath $subRaw -AllowEmpty
  $globRegex = ConvertTo-CrgMcpGlobRegex -Glob $globRaw
  $matchFileNameOnly = (-not [string]::IsNullOrEmpty($globRaw)) -and (-not $globRaw.Contains('/')) -and (-not $globRaw.Contains('\'))
  $expr = if ($literal) { [regex]::Escape($pattern) } else { $pattern }
  $options = [Text.RegularExpressions.RegexOptions]::CultureInvariant
  if (-not $caseSensitive) { $options = $options -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase }
  $regex = [regex]::new($expr, $options, [TimeSpan]::FromSeconds(2))
  return [pscustomobject]@{
    SubPath = $subPath; GlobRegex = $globRegex; MatchFileNameOnly = $matchFileNameOnly
    Regex = $regex; MaxMatches = $maxMatches
  }
}

function Invoke-CrgMcpGrepFiles {
  param([object]$ValidatedArgs)
  $subPath = $ValidatedArgs.SubPath
  $subIsFile = Assert-CrgMcpValidSubPath -SubPath $subPath
  $globRegex = $ValidatedArgs.GlobRegex
  $matchFileNameOnly = $ValidatedArgs.MatchFileNameOnly
  $regex = $ValidatedArgs.Regex
  $maxMatches = $ValidatedArgs.MaxMatches

  $hits = [System.Collections.Generic.List[string]]::new()
  $totalBytes = 0
  $maxBytes = 262144
  $truncated = $false
  $skippedBinary = 0
  $skippedOversizeLines = 0
  $oversizeExamples = [System.Collections.Generic.List[string]]::new()
  $scannedFiles = 0

  foreach ($item in $inventoryEntries) {
    if (-not (Test-CrgMcpInSubPath -EntryPath $item.Path -SubPath $subPath -SubPathIsFile $subIsFile)) { continue }
    if (-not (Test-CrgMcpGlobMatch -Regex $globRegex -RelativePath $item.Path -MatchFileNameOnly $matchFileNameOnly)) { continue }
    if ($truncated) { break }
    $file = Get-CrgMcpPinnedTextFile -Entry $item
    if (-not $file.IsText) { $skippedBinary++; continue }
    $scannedFiles++
    for ($idx = 0; $idx -lt $file.TotalLines; $idx++) {
      $lineText = $null
      $lineLen = 0L
      if (-not $file.TryReadLineForGrep($idx, [CrgGeminiMcp.PinnedTextFile]::MaxGrepLineBytes, [ref]$lineText, [ref]$lineLen)) {
        $skippedOversizeLines++
        if ($oversizeExamples.Count -lt 3) { $oversizeExamples.Add($item.Path + ':' + ($idx + 1)) }
        continue
      }
      if ($regex.IsMatch($lineText)) {
        $preview = if ($lineText.Length -gt 400) {
          $cutLen = if ([char]::IsHighSurrogate($lineText[399])) { 399 } else { 400 }
          $lineText.Substring(0, $cutLen) + '...'
        } else { $lineText }
        $entryLine = $item.Path + ':' + ($idx + 1) + ': ' + $preview
        $entryBytes = $utf8Out.GetByteCount($entryLine) + 1
        if ($hits.Count -ge $maxMatches -or ($totalBytes + $entryBytes) -gt $maxBytes) {
          $truncated = $true
          break
        }
        $hits.Add($entryLine)
        $totalBytes += $entryBytes
      }
    }
  }

  $notes = [System.Collections.Generic.List[string]]::new()
  if ($truncated) { $notes.Add('[truncated at output bound; narrow subPath, glob, or pattern]') }
  if ($skippedOversizeLines -gt 0) {
    $notes.Add("[coverage note: skipped $skippedOversizeLines line(s) exceeding 4 MiB grep working set (for example $($oversizeExamples.ToArray() -join ', ')); inspect with read_file startLine/charOffset]")
  }
  if ($skippedBinary -gt 0) { $notes.Add("[coverage note: skipped $skippedBinary binary or non-UTF-8 file(s) across $scannedFiles scanned text file(s)]") }
  if ($hits.Count -eq 0) {
    if ($notes.Count -gt 0) { return ('NO_MATCHES' + "`n" + ($notes.ToArray() -join "`n")) }
    return 'NO_MATCHES'
  }
  foreach ($n in $notes) { $hits.Add($n) }
  return ($hits.ToArray() -join "`n")
}

function Read-CrgMcpListFilesArgs {
  param([object]$Arguments)
  $subRaw = Get-CrgMcpStrictString -Arguments $Arguments -Name 'subPath' -MaxLength $script:CrgMcpMaxPathLength
  $globRaw = Get-CrgMcpStrictString -Arguments $Arguments -Name 'glob' -MaxLength 4096
  $maxEntries = Get-CrgMcpStrictInt -Arguments $Arguments -Name 'maxEntries' -Default 500 -Min 1 -Max 2000
  $subPath = Normalize-CrgMcpRelativePath -RawPath $subRaw -AllowEmpty
  $globRegex = ConvertTo-CrgMcpGlobRegex -Glob $globRaw
  $matchFileNameOnly = (-not [string]::IsNullOrEmpty($globRaw)) -and (-not $globRaw.Contains('/')) -and (-not $globRaw.Contains('\'))
  return [pscustomobject]@{
    SubPath = $subPath; GlobRegex = $globRegex; MatchFileNameOnly = $matchFileNameOnly; MaxEntries = $maxEntries
  }
}

function Invoke-CrgMcpListFiles {
  param([object]$ValidatedArgs)
  $subPath = $ValidatedArgs.SubPath
  $subIsFile = Assert-CrgMcpValidSubPath -SubPath $subPath
  $globRegex = $ValidatedArgs.GlobRegex
  $matchFileNameOnly = $ValidatedArgs.MatchFileNameOnly
  $maxEntries = $ValidatedArgs.MaxEntries

  $out = [System.Collections.Generic.List[string]]::new()
  $totalBytes = 0
  $maxBytes = 262144
  $truncated = $false
  foreach ($item in $inventoryEntries) {
    if (-not (Test-CrgMcpInSubPath -EntryPath $item.Path -SubPath $subPath -SubPathIsFile $subIsFile)) { continue }
    if (-not (Test-CrgMcpGlobMatch -Regex $globRegex -RelativePath $item.Path -MatchFileNameOnly $matchFileNameOnly)) { continue }
    $entryBytes = $utf8Out.GetByteCount($item.Path) + 1
    if ($out.Count -ge $maxEntries -or ($totalBytes + $entryBytes) -gt $maxBytes) {
      $truncated = $true
      break
    }
    $out.Add($item.Path)
    $totalBytes += $entryBytes
  }
  if ($out.Count -eq 0) { return 'NO_FILES' }
  if ($truncated) { $out.Add('[truncated at output bound; narrow subPath or glob]') }
  return ($out.ToArray() -join "`n")
}

$stdin = [Console]::OpenStandardInput()
$stdout = [Console]::OpenStandardOutput()
# Advertise only MCP 2025-06-18 (single-message JSON-RPC without batch arrays),
# matching this dispatcher's strict single-object frame grammar.
$supportedProtocols = [string[]]@('2025-06-18')

function Send-CrgMcpMessage {
  param([object]$Payload)
  $json = (ConvertTo-Json -InputObject $Payload -Depth 16 -Compress) + "`n"
  $bytes = $utf8Out.GetBytes($json)
  $stdout.Write($bytes, 0, $bytes.Length)
  $stdout.Flush()
}

# Bounded line reader: enforces a 128 KiB frame cap before decoding or JSON
# parsing so extended-length paths fit while oversized frames cannot allocate
# unbounded memory. Transport I/O errors propagate to terminate the server;
# only UTF-8 decoding errors on an already consumed frame return DecodeError.
$readBuf = New-Object byte[] 4096
$readPos = 0
$readLen = 0
$eofReached = $false

function Read-CrgMcpLineBounded {
  param([int]$MaxBytes = 131072)
  $frame = [IO.MemoryStream]::new()
  $overflow = $false
  try {
    while ($true) {
      if ($script:readPos -ge $script:readLen) {
        $script:readLen = $stdin.Read($script:readBuf, 0, $script:readBuf.Length)
        $script:readPos = 0
        if ($script:readLen -le 0) {
          $script:eofReached = $true
          if ($frame.Length -eq 0 -and -not $overflow) { return [pscustomobject]@{ Eof = $true; Overflow = $false; DecodeError = $false; Text = $null } }
          break
        }
      }
      $b = $script:readBuf[$script:readPos++]
      if ($b -eq 10) { break }
      if (-not $overflow) {
        if ($frame.Length -ge $MaxBytes) { $overflow = $true }
        else { $frame.WriteByte($b) }
      }
    }
    if ($overflow) { return [pscustomobject]@{ Eof = $false; Overflow = $true; DecodeError = $false; Text = $null } }
    $arr = $frame.ToArray()
    $end = $arr.Length
    if ($end -gt 0 -and $arr[$end - 1] -eq 13) { $end-- }
    try {
      $decoded = $utf8Strict.GetString($arr, 0, $end)
      return [pscustomobject]@{ Eof = $false; Overflow = $false; DecodeError = $false; Text = $decoded }
    } catch [Text.DecoderFallbackException] {
      return [pscustomobject]@{ Eof = $false; Overflow = $false; DecodeError = $true; Text = $null }
    }
  } finally {
    $frame.Dispose()
  }
}

try {
  while (-not $eofReached) {
    $frameRes = Read-CrgMcpLineBounded -MaxBytes $script:CrgMcpMaxFrameBytes
    if ($frameRes.Eof) { break }
    if ($frameRes.DecodeError) {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Invalid UTF-8 frame' } }
      continue
    }
    if ($frameRes.Overflow) {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32600; message = 'Request frame exceeds size limit' } }
      continue
    }
    $line = $frameRes.Text
    # Skip only literally empty transport lines; pass any nonempty line (including
    # ASCII or Unicode whitespace such as NBSP) to the strict JSON parser so
    # malformed frames return JSON-RPC -32700 instead of vanishing silently.
    if ($line.Length -eq 0) { continue }
    $req = $null
    try { $req = ConvertFrom-CrgMcpStrictJsonObject -Text $line }
    catch {
      $inner = $_.Exception
      while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
      if ($inner -is [IO.InvalidDataException]) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32600; message = 'Invalid JSON-RPC request object' } }
      } else {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32700; message = 'Parse error' } }
      }
      continue
    }

    $idField = Get-CrgMcpField -Object $req -Name 'id'
    $hasId = $idField.Present
    $idProp = $null
    if ($hasId) {
      $idParsed = ConvertFrom-CrgMcpRequestIdNode -Node $idField.Node
      if (-not $idParsed.Valid) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $null; error = @{ code = -32600; message = 'Invalid JSON-RPC request id' } }
        continue
      }
      $idProp = $idParsed.Value
    }
    $rpcField = Get-CrgMcpField -Object $req -Name 'jsonrpc'
    if (-not $rpcField.Present -or -not [string]::Equals($rpcField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
        -not [string]::Equals($rpcField.Node.StringValue, '2.0', [StringComparison]::Ordinal)) {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $(if ($hasId) { $idProp } else { $null }); error = @{ code = -32600; message = 'Invalid JSON-RPC version' } }
      continue
    }
    $methodField = Get-CrgMcpField -Object $req -Name 'method'
    if (-not $methodField.Present -or -not [string]::Equals($methodField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
        [string]::IsNullOrWhiteSpace($methodField.Node.StringValue)) {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $(if ($hasId) { $idProp } else { $null }); error = @{ code = -32600; message = 'Missing method' } }
      continue
    }
    $method = [string]$methodField.Node.StringValue
    # JSON-RPC 2.0 notifications omit id and must never receive a response.
    if (-not $hasId) { continue }

    $paramsField = Get-CrgMcpField -Object $req -Name 'params'
    $params = $null
    if ($paramsField.Present) {
      if (-not [string]::Equals($paramsField.Node.Kind, 'object', [StringComparison]::Ordinal)) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'params must be a JSON object' } }
        continue
      }
      $params = $paramsField.Node
    }

    if ([string]::Equals($method, 'initialize', [StringComparison]::Ordinal)) {
      $protoField = Get-CrgMcpField -Object $params -Name 'protocolVersion'
      $capsField = Get-CrgMcpField -Object $params -Name 'capabilities'
      $clientField = Get-CrgMcpField -Object $params -Name 'clientInfo'
      if (-not $protoField.Present -or -not [string]::Equals($protoField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
          [string]::IsNullOrWhiteSpace($protoField.Node.StringValue) -or $protoField.Node.StringValue.Length -gt 64 -or
          $protoField.Node.StringValue -match '[\x00-\x1f\x7f]') {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'initialize requires a nonempty string protocolVersion' } }
        continue
      }
      if (-not $capsField.Present -or -not [string]::Equals($capsField.Node.Kind, 'object', [StringComparison]::Ordinal)) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'initialize requires a capabilities JSON object' } }
        continue
      }
      if (-not $clientField.Present -or -not [string]::Equals($clientField.Node.Kind, 'object', [StringComparison]::Ordinal)) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'initialize requires a clientInfo JSON object' } }
        continue
      }
      $clientNameField = Get-CrgMcpField -Object $clientField.Node -Name 'name'
      $clientVerField = Get-CrgMcpField -Object $clientField.Node -Name 'version'
      if (-not $clientNameField.Present -or -not [string]::Equals($clientNameField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
          [string]::IsNullOrWhiteSpace($clientNameField.Node.StringValue) -or $clientNameField.Node.StringValue.Length -gt 256 -or
          $clientNameField.Node.StringValue -match '[\x00-\x1f\x7f]' -or
          -not $clientVerField.Present -or -not [string]::Equals($clientVerField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
          [string]::IsNullOrWhiteSpace($clientVerField.Node.StringValue) -or $clientVerField.Node.StringValue.Length -gt 128 -or
          $clientVerField.Node.StringValue -match '[\x00-\x1f\x7f]') {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'initialize clientInfo requires nonempty string name and version' } }
        continue
      }
      $protoStr = [string]$protoField.Node.StringValue
      $negotiated = if ([System.Linq.Enumerable]::Contains($supportedProtocols, $protoStr, [StringComparer]::Ordinal)) { $protoStr } else { '2025-06-18' }
      Send-CrgMcpMessage -Payload @{
        jsonrpc = '2.0'; id = $idProp
        result = @{
          protocolVersion = $negotiated
          capabilities = @{ tools = @{} }
          serverInfo = @{ name = 'crg_search'; version = '1.0.0' }
        }
      }
    } elseif ([string]::Equals($method, 'ping', [StringComparison]::Ordinal)) {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; result = @{} }
    } elseif ([string]::Equals($method, 'tools/list', [StringComparison]::Ordinal)) {
      Send-CrgMcpMessage -Payload @{
        jsonrpc = '2.0'; id = $idProp
        result = @{
          tools = @(
            @{
              name = 'read_file'
              description = 'Read-only line-numbered reader for files in the validated review snapshot (DIFF.patch, SCOPE.md, evidence files, and REVIEW_SRC/), reporting BOM/EOL/final-newline format metadata and supporting intra-line charOffset continuation or bounded rawOffset/rawLength hex inspection.'
              inputSchema = @{
                type = 'object'
                properties = @{
                  path = @{ type = 'string'; description = 'Relative path inside the review snapshot (for example DIFF.patch or REVIEW_SRC/scripts/paired-governance.psm1).' }
                  startLine = @{ type = 'integer'; description = '1-based start line (default 1).' }
                  endLine = @{ type = 'integer'; description = '1-based inclusive end line (default startLine+399).' }
                  charOffset = @{ type = 'integer'; description = 'Optional 0-based character offset within startLine for resuming a long line truncated at the 256 KiB page bound (default 0).' }
                  rawOffset = @{ type = 'integer'; description = 'Optional 0-based byte offset for bounded lowercase-hex raw byte inspection (works on text and binary files).' }
                  rawLength = @{ type = 'integer'; description = 'Optional byte count for raw byte inspection (1..65536, default 4096 when rawOffset is specified).' }
                }
                required = @('path')
              }
            },
            @{
              name = 'grep_files'
              description = 'Read-only search over UTF-8 files in the validated review snapshot (DIFF.patch, evidence files, and REVIEW_SRC/).'
              inputSchema = @{
                type = 'object'
                properties = @{
                  pattern = @{ type = 'string'; description = 'Regex or literal search pattern.' }
                  subPath = @{ type = 'string'; description = 'Optional relative file or directory inside the snapshot (for example REVIEW_SRC or REVIEW_SRC/scripts).' }
                  glob = @{ type = 'string'; description = 'Optional filename or relative path wildcard filter (for example *.ps1 or REVIEW_SRC/**/*.md).' }
                  caseSensitive = @{ type = 'boolean'; description = 'Whether matching is case-sensitive (default true).' }
                  literal = @{ type = 'boolean'; description = 'Treat pattern as literal text rather than regex (default false).' }
                  maxMatches = @{ type = 'integer'; description = 'Maximum matching lines to return (1..500, default 200).' }
                }
                required = @('pattern')
              }
            },
            @{
              name = 'list_files'
              description = 'Read-only listing of relative file paths in the validated review snapshot (excluding harness files).'
              inputSchema = @{
                type = 'object'
                properties = @{
                  subPath = @{ type = 'string'; description = 'Optional relative directory inside the snapshot (for example REVIEW_SRC).' }
                  glob = @{ type = 'string'; description = 'Optional filename or relative path wildcard filter.' }
                  maxEntries = @{ type = 'integer'; description = 'Maximum paths to return (1..2000, default 500).' }
                }
              }
            }
          )
        }
      }
    } elseif ([string]::Equals($method, 'tools/call', [StringComparison]::Ordinal)) {
      $toolNameField = Get-CrgMcpField -Object $params -Name 'name'
      $toolArgsField = Get-CrgMcpField -Object $params -Name 'arguments'
      if (-not $toolNameField.Present -or -not [string]::Equals($toolNameField.Node.Kind, 'string', [StringComparison]::Ordinal) -or
          [string]::IsNullOrWhiteSpace($toolNameField.Node.StringValue)) {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'tools/call requires a string name' } }
        continue
      }
      $toolArgs = $null
      if ($toolArgsField.Present) {
        if (-not [string]::Equals($toolArgsField.Node.Kind, 'object', [StringComparison]::Ordinal)) {
          Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = 'tools/call arguments must be a JSON object' } }
          continue
        }
        $toolArgs = $toolArgsField.Node
      }
      $toolName = [string]$toolNameField.Node.StringValue
      $validatedToolArgs = $null
      try {
        if ([string]::Equals($toolName, 'read_file', [StringComparison]::Ordinal)) {
          $validatedToolArgs = Read-CrgMcpReadFileArgs -Arguments $toolArgs
        } elseif ([string]::Equals($toolName, 'grep_files', [StringComparison]::Ordinal)) {
          $validatedToolArgs = Read-CrgMcpGrepFilesArgs -Arguments $toolArgs
        } elseif ([string]::Equals($toolName, 'list_files', [StringComparison]::Ordinal)) {
          $validatedToolArgs = Read-CrgMcpListFilesArgs -Arguments $toolArgs
        } else {
          Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = "Unknown tool: $toolName" } }
          continue
        }
      } catch {
        Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32602; message = ('Invalid params: ' + $_.Exception.Message) } }
        continue
      }
      try {
        $text = if ([string]::Equals($toolName, 'read_file', [StringComparison]::Ordinal)) {
          Invoke-CrgMcpReadFile -ValidatedArgs $validatedToolArgs
        } elseif ([string]::Equals($toolName, 'grep_files', [StringComparison]::Ordinal)) {
          Invoke-CrgMcpGrepFiles -ValidatedArgs $validatedToolArgs
        } else {
          Invoke-CrgMcpListFiles -ValidatedArgs $validatedToolArgs
        }
        Send-CrgMcpMessage -Payload @{
          jsonrpc = '2.0'; id = $idProp
          result = @{ content = @(@{ type = 'text'; text = $text }); isError = $false }
        }
      } catch {
        Send-CrgMcpMessage -Payload @{
          jsonrpc = '2.0'; id = $idProp
          result = @{ content = @(@{ type = 'text'; text = ('ERROR: ' + $_.Exception.Message) }); isError = $true }
        }
      }
    } else {
      Send-CrgMcpMessage -Payload @{ jsonrpc = '2.0'; id = $idProp; error = @{ code = -32601; message = "Method not found: $method" } }
    }
  }
} finally {
  Close-CrgMcpOpenCache
}
