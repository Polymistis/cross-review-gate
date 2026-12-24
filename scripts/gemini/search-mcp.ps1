# Read-only file server for the Gemini reviewer, MCP over stdin and stdout.
# The built-in file read of `agy` returned files outside the review root, so
# the reviewer reads through this server alone. It serves the files of the
# snapshot's inventory and no others, and only bytes with the digest that
# inventory gives.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReviewRoot,
  [Parameter(Mandatory = $true)][string]$InventoryPath,
  [Parameter(Mandatory = $true)][string]$InventorySha256
)
$ErrorActionPreference = 'Stop'

Add-Type -ErrorAction Stop -ReferencedAssemblies 'System.Core' -TypeDefinition @'
namespace CrgGeminiMcp {
  using System;
  using System.Collections.Generic;
  using System.Diagnostics;
  using System.IO;
  using System.Linq;
  using System.Runtime.InteropServices;
  using System.Security.Cryptography;
  using System.Text;
  using System.Text.RegularExpressions;
  using System.Threading.Tasks;
  using Microsoft.Win32.SafeHandles;

  public sealed class SnapshotServer {
    // `agy` cuts a tool answer above 10,240 bytes, all its parts together,
    // and drops the middle; on 2026-12-23 no setting that was tried changed
    // that. The content of an answer and the lines that describe it stay
    // below the limit together.
    const int PageBytes = 8200;
    const int NoteBytes = 700;
    const int NamedPages = 40;
    const int RawPageBytes = PageBytes / 2;
    const int MaxRequestBytes = 131072;
    const int MaxPreviewChars = 400;
    const int SearchSeconds = 30;
    const int Threads = 4;

    sealed class Entry {
      public string Path, FullPath, Sha256;
      public long Length;
      public Text Held;
    }

    sealed class Text {
      public string All;
      public int[] Starts;
      public string Format, Refusal;

      public int End(int line) {
        int end = line + 1 < Starts.Length ? Starts[line + 1] - 1 : All.Length;
        if (end == All.Length && end > Starts[line] && All[end - 1] == '\n') { end--; }
        if (end < All.Length && end > Starts[line] && All[end - 1] == '\r') { end--; }
        return end;
      }
    }

    sealed class Group {
      public string Name;
      public int Total, Last, Size, Stopped;
      public readonly List<string> Lines = new List<string>();
      public readonly List<int> Numbers = new List<int>();
    }

    [StructLayout(LayoutKind.Sequential)]
    struct FileInformation {
      public uint Attributes, CreationLow, CreationHigh, AccessLow, AccessHigh, WriteLow, WriteHigh;
      public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInformation info);

    readonly List<Entry> entries = new List<Entry>();
    readonly Dictionary<string, Entry> byPath = new Dictionary<string, Entry>(StringComparer.Ordinal);
    readonly HashSet<string> folders = new HashSet<string>(StringComparer.Ordinal);

    public SnapshotServer(string root, string inventoryPath, string inventorySha256) {
      byte[] bytes = ReadChecked(inventoryPath, -1, inventorySha256, false);
      string[] lines = new UTF8Encoding(false, true).GetString(bytes).Split('\n');
      if (lines.Length < 3 || lines[0] != "crg-gemini-snapshot-inventory v1" || lines[lines.Length - 1].Length != 0 ||
          !String.Equals(lines[1], "root " + root, StringComparison.OrdinalIgnoreCase)) {
        throw new InvalidDataException("the snapshot inventory does not describe the review root");
      }
      for (int i = 2; i < lines.Length - 1; i++) {
        Match m = Regex.Match(lines[i], @"\A(?:file ([0-9]{1,18}) ([0-9a-f]{64})|dir) ([^/\\:]+(?:/[^/\\:]+)*)\z");
        string path = m.Groups[3].Value;
        string[] parts = path.Split('/');
        if (!m.Success || parts.Contains(".") || parts.Contains("..") || String.Equals(parts[0], ".agents", StringComparison.OrdinalIgnoreCase)) {
          throw new InvalidDataException("the snapshot inventory holds a record that names no file or folder of the review root");
        }
        if (m.Groups[1].Success) {
          Entry entry = new Entry { Path = path, FullPath = root + "\\" + path.Replace('/', '\\'), Length = Int64.Parse(m.Groups[1].Value), Sha256 = m.Groups[2].Value };
          entries.Add(entry);
          byPath.Add(path, entry);
        } else { folders.Add(path); }
        for (int slash = path.LastIndexOf('/'); slash > 0; slash = path.LastIndexOf('/', slash - 1)) { folders.Add(path.Substring(0, slash)); }
      }
      // The first search needs every file. Loading starts here, while the
      // reviewer is still at its first step. A failure is not lost: the use
      // of the file repeats the load and refuses.
      Task.Factory.StartNew(() => Parallel.ForEach(entries, new ParallelOptions { MaxDegreeOfParallelism = Threads }, entry => {
        try { Load(entry); } catch (Exception) { }
      }), TaskCreationOptions.LongRunning);
    }

    // Opens the file itself and not what a link leads to, refuses a link and a
    // file with a second name, and returns the bytes only with the expected
    // length and digest. With textOnly, null stands for a file that begins
    // like a binary one: nothing of it is served, so its digest is not needed.
    static byte[] ReadChecked(string path, long length, string sha256, bool textOnly) {
      using (SafeFileHandle handle = CreateFileW(@"\\?\" + path, 0x80000000u, 1u, IntPtr.Zero, 3u, 0x00200000u, IntPtr.Zero)) {
        if (handle.IsInvalid) { throw new IOException("a file of the review root could not be opened (Win32 error " + Marshal.GetLastWin32Error() + ")"); }
        FileInformation info;
        if (!GetFileInformationByHandle(handle, out info) || (info.Attributes & 0x410u) != 0 || info.Links != 1u) {
          throw new IOException("a path of the review root is not an ordinary file with one name");
        }
        using (FileStream stream = new FileStream(handle, FileAccess.Read, 1)) {
          if (stream.Length > Int32.MaxValue || (length >= 0 && stream.Length != length)) { throw new IOException("a file differs from the snapshot inventory in length"); }
          byte[] bytes = new byte[stream.Length];
          int have = 0;
          while (have < bytes.Length) {
            int read = stream.Read(bytes, have, have == 0 ? Math.Min(8192, bytes.Length) : bytes.Length - have);
            if (read <= 0) { throw new IOException("a file ended before its length"); }
            if (have == 0 && textOnly && Array.IndexOf(bytes, (byte)0, 0, read) >= 0) { return null; }
            have += read;
          }
          using (SHA256Cng sha = new SHA256Cng()) {
            if (BitConverter.ToString(sha.ComputeHash(bytes)).Replace("-", "").ToLowerInvariant() != sha256) { throw new IOException("a file differs from the snapshot inventory in its digest"); }
          }
          return bytes;
        }
      }
    }

    Text Load(Entry entry) {
      lock (entry) {
        if (entry.Held != null) { return entry.Held; }
        Text text = new Text();
        byte[] bytes = ReadChecked(entry.FullPath, entry.Length, entry.Sha256, true);
        if (bytes == null || Array.IndexOf(bytes, (byte)0) >= 0) { text.Refusal = "contains NUL bytes"; }
        else {
          bool bom = bytes.Length >= 3 && bytes[0] == 239 && bytes[1] == 187 && bytes[2] == 191;
          try { text.All = new UTF8Encoding(false, true).GetString(bytes, bom ? 3 : 0, bytes.Length - (bom ? 3 : 0)); }
          catch (DecoderFallbackException) { text.Refusal = "is not valid UTF-8"; }
          if (text.Refusal == null) { Index(text, bytes.Length, bom); }
        }
        entry.Held = text;
        return text;
      }
    }

    static void Index(Text text, int byteLength, bool bom) {
      string all = text.All;
      List<int> starts = new List<int>();
      int crlf = 0, carriage = all.Count(c => c == '\r');
      for (int at = 0; at < all.Length; ) {
        starts.Add(at);
        int feed = all.IndexOf('\n', at);
        if (feed > at && all[feed - 1] == '\r') { crlf++; }
        at = feed < 0 ? all.Length : feed + 1;
      }
      text.Starts = starts.ToArray();
      bool final = all.Length > 0 && all[all.Length - 1] == '\n';
      int lf = starts.Count - (final || starts.Count == 0 ? 0 : 1) - crlf;
      text.Format = String.Format("[format: bytes={0}, bom={1}, eol={2} (lf={3} crlf={4} bareCr={5}), finalNewline={6}]", byteLength, bom ? "utf8" : "none",
        crlf > 0 && lf > 0 ? "mixed" : crlf > 0 ? "crlf" : lf > 0 ? "lf" : "none", lf, crlf, carriage - crlf, final ? "yes" : "no");
    }

    static string Short(string path) { return path.Length <= 200 ? path : "..." + path.Substring(path.Length - 200); }

    static string Relative(string path) {
      string rel = path.Replace('\\', '/');
      while (rel.StartsWith("./", StringComparison.Ordinal)) { rel = rel.Substring(2); }
      return rel == "." ? "" : rel.TrimEnd('/');
    }

    Entry Find(string path) {
      Entry entry;
      string rel = Relative(path);
      if (byPath.TryGetValue(rel, out entry)) { return entry; }
      throw new ArgumentException("path '" + Short(path) + "' " + (folders.Contains(rel) ? "is a folder; use list_files or grep_files with subPath" : "is no file of the review folder; paths are relative to it, and list_files gives them"));
    }

    // Adds the page that begins at the given line and character to `body` and
    // moves both to where the next page begins. A line longer than a page
    // fills pages of its own; every other line stays whole.
    static void AddPage(Text text, int last, ref int line, ref int offset, StringBuilder body) {
      int room = PageBytes;
      for (bool first = true; line <= last; first = false) {
        string prefix = offset > 0 ? (line + 1) + "[+" + offset + "]: " : (line + 1) + ": ";
        int from = text.Starts[line] + offset, end = text.End(line), at = from, left = room - prefix.Length - 1;
        while (at < end) {
          char c = text.All[at];
          int width = Char.IsHighSurrogate(c) ? 4 : c < 0x80 ? 1 : c < 0x800 ? 2 : 3;
          if (width > left) { break; }
          left -= width;
          at += width == 4 ? 2 : 1;
        }
        if (at < end && !first) { return; }
        body.Append('\n').Append(prefix).Append(text.All, from, at - from);
        if (at < end) { offset += at - from; return; }
        room = left;
        line++;
        offset = 0;
        if (room < 16) { return; }
      }
    }

    public string Read(string path, long startLine, long endLine, long charOffset) {
      Entry entry = Find(path);
      Text text = Load(entry);
      if (text.Refusal != null) { throw new InvalidDataException("file '" + Short(entry.Path) + "' " + text.Refusal + "; rawOffset and rawLength show its bytes"); }
      int total = text.Starts.Length;
      if (startLine < 1 || endLine < startLine || charOffset < 0) { throw new ArgumentException("startLine begins at 1, endLine is not below it, and charOffset is not negative"); }
      if (startLine > total) { return "[no lines from " + startLine + " on; " + Short(entry.Path) + " has " + total + " lines]\n" + text.Format; }
      int line = (int)startLine - 1, last = (int)Math.Min(endLine, total) - 1, offset = 0, length = text.End(line) - text.Starts[line];
      if (charOffset > length || (charOffset > 0 && charOffset < length && Char.IsLowSurrogate(text.All[text.Starts[line] + (int)charOffset]))) {
        throw new ArgumentException("charOffset is beyond line " + startLine + " (" + length + " characters) or inside a character");
      }
      offset = (int)charOffset;
      StringBuilder body = new StringBuilder();
      AddPage(text, last, ref line, ref offset, body);
      int shown = offset > 0 ? line + 1 : line;
      // The range header stands before the content, so that no content can
      // pass for one.
      StringBuilder head = new StringBuilder("[showing lines " + startLine + ".." + shown + " of " + total + (shown == total && offset == 0 ? " (EOF)" : "") + " in " + Short(entry.Path));
      if (offset > 0) { head.Append("; line " + shown + " up to character " + offset + " of " + (text.End(line) - text.Starts[line])); }
      if (line <= last) {
        List<string> pages = new List<string>();
        while (line <= last && pages.Count < NamedPages) {
          int from = line + 1, at = offset;
          AddPage(text, last, ref line, ref offset, new StringBuilder());
          pages.Add(from + "-" + (offset > 0 ? line + 1 : line) + (at > 0 ? "+" + at : ""));
        }
        head.Append("; NOT shown yet, one call per page, request all needed pages together in one turn (startLine-endLine, +N is charOffset): " + String.Join(", ", pages));
        if (line <= last) { head.Append(", then from startLine " + (line + 1) + (offset > 0 ? " charOffset " + offset : "") + " on"); }
      }
      return head.Append("]\n").Append(text.Format).Append(body).ToString();
    }

    public string ReadRaw(string path, long offset, long length) {
      Entry entry = Find(path);
      if (offset < 0 || offset >= entry.Length || length < 1) { throw new ArgumentException("rawOffset must lie in the file (" + entry.Length + " bytes) and rawLength must be positive"); }
      byte[] bytes = ReadChecked(entry.FullPath, entry.Length, entry.Sha256, false);
      long end = Math.Min(entry.Length, length > entry.Length ? entry.Length : offset + length);
      int count = (int)Math.Min(RawPageBytes, end - offset);
      string rest = String.Join(", ", Enumerable.Range(1, NamedPages).Select(n => offset + (long)n * RawPageBytes).Where(at => at < end));
      long next = offset + (NamedPages + 1L) * RawPageBytes;
      return "[showing " + count + " raw bytes from rawOffset " + offset + " of " + entry.Length + " in " + Short(entry.Path) +
        (rest.Length > 0 ? "; NOT shown yet, one call with rawLength " + RawPageBytes + " per page, rawOffset: " + rest + (next < end ? ", then from " + next + " on" : "") : "") + "]\n" +
        BitConverter.ToString(bytes, (int)offset, count).Replace("-", "").ToLowerInvariant();
    }

    List<Entry> Select(string subPath, string glob) {
      string rel = Relative(subPath);
      if (rel.Length > 0 && !byPath.ContainsKey(rel) && !folders.Contains(rel)) { throw new ArgumentException("subPath '" + Short(subPath) + "' is no file or folder of the review folder; paths are relative to it"); }
      string shape = glob.Replace('\\', '/');
      bool nameOnly = shape.IndexOf('/') < 0;
      string expression = Regex.Replace(Regex.Escape(shape), @"(?<=\A|/)\\\*\\\*/", "(?:.+/)?").Replace(@"\*\*", ".*").Replace(@"\*", "[^/]*").Replace(@"\?", "[^/]");
      expression = Regex.Replace(expression, @"\\\{([^{}]*,[^{}]*)\}", m => "(?:" + m.Groups[1].Value.Replace(',', '|') + ")");
      Regex filter = new Regex(@"\A" + expression + @"\z",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));
      return entries.Where(e => (rel.Length == 0 || e.Path == rel || e.Path.StartsWith(rel + "/", StringComparison.Ordinal)) &&
        (shape.Length == 0 || filter.IsMatch(nameOnly ? e.Path.Substring(e.Path.LastIndexOf('/') + 1) : e.Path))).ToList();
    }

    // Shows lines in order until the page is full. What does not fit is
    // counted for each group, so that nothing is left out unsaid.
    static string Fill(List<Group> groups, string unit, string advice) {
      StringBuilder body = new StringBuilder(), rest = new StringBuilder();
      int room = PageBytes, shown = 0, total = groups.Sum(g => g.Total), unnamed = 0, unnamedTotal = 0;
      bool full = false;
      foreach (Group group in groups) {
        int here = 0;
        while (!full && here < group.Lines.Count) {
          int size = Encoding.UTF8.GetByteCount(group.Lines[here]) + 1;
          if (size > room) { full = true; break; }
          room -= size;
          body.Append('\n').Append(group.Lines[here++]);
        }
        full |= here < group.Total;
        shown += here;
        if (here == group.Total) { continue; }
        string name = Short(group.Name) + ": " + (group.Total - here) + (here < group.Numbers.Count ? " (lines " + group.Numbers[here] + ".." + group.Last + ")" : "");
        if (Encoding.UTF8.GetByteCount(rest.ToString()) + Encoding.UTF8.GetByteCount(name) + 2 > NoteBytes) { unnamed++; unnamedTotal += group.Total - here; continue; }
        rest.Append(rest.Length > 0 ? ", " : "").Append(name);
      }
      if (shown == total) { return "[" + total + " " + unit + "]" + body; }
      if (unnamed > 0) { rest.Append((rest.Length > 0 ? ", " : "") + "in " + unnamed + " more: " + unnamedTotal); }
      return "[" + total + " " + unit + ", " + shown + " shown; NOT shown: " + rest + "; " + advice + "]" + body;
    }

    public string Grep(string pattern, string subPath, string glob, bool caseSensitive, bool literal) {
      if (pattern.Length == 0 || pattern.Length > 512) { throw new ArgumentException("pattern must have 1 to 512 characters"); }
      Regex regex = new Regex(literal ? Regex.Escape(pattern) : pattern, RegexOptions.CultureInvariant | (caseSensitive ? RegexOptions.None : RegexOptions.IgnoreCase), TimeSpan.FromSeconds(2));
      List<Entry> files = Select(subPath, glob);
      if (files.Count == 0) { return "NO_FILES: glob or subPath selects no file, so nothing was searched; a glob with a slash begins at the review folder"; }
      Group[] found = new Group[files.Count];
      int skipped = 0;
      Stopwatch clock = Stopwatch.StartNew();
      try {
        Parallel.For(0, files.Count, new ParallelOptions { MaxDegreeOfParallelism = Threads }, i => {
          Text text = Load(files[i]);
          if (text.Refusal != null) { System.Threading.Interlocked.Increment(ref skipped); return; }
          Group group = found[i] = new Group { Name = files[i].Path };
          for (int line = 0; line < text.Starts.Length; line++) {
            if (clock.ElapsedMilliseconds > SearchSeconds * 1000) { throw new TimeoutException("the search took more than " + SearchSeconds + " seconds; use a simpler pattern, or subPath or glob"); }
            int start = text.Starts[line], length = text.End(line) - start;
            try { if (!regex.Match(text.All, start, length).Success) { continue; } }
            catch (RegexMatchTimeoutException) { group.Stopped = line + 1; return; }
            group.Total++;
            group.Last = line + 1;
            if (group.Size > PageBytes) { continue; }
            int cut = length <= MaxPreviewChars ? length : Char.IsHighSurrogate(text.All[start + MaxPreviewChars - 1]) ? MaxPreviewChars - 1 : MaxPreviewChars;
            group.Numbers.Add(line + 1);
            string hit = files[i].Path + ":" + (line + 1) + ": " + text.All.Substring(start, cut) + (cut < length ? "..." : "");
            group.Lines.Add(hit);
            group.Size += hit.Length;
          }
        });
      } catch (AggregateException e) { throw e.Flatten().InnerExceptions[0]; }
      List<Group> groups = found.Where(g => g != null && g.Total > 0).ToList();
      string note = skipped > 0 ? "\n[" + skipped + " binary or non-UTF-8 files were not searched]" : "";
      List<Group> stopped = found.Where(g => g != null && g.Stopped > 0).ToList();
      if (stopped.Count > 0) {
        int size = 0;
        List<string> names = stopped.Select(g => Short(g.Name) + " from line " + g.Stopped + " on").TakeWhile(n => (size += Encoding.UTF8.GetByteCount(n) + 2) <= NoteBytes).ToList();
        note += "\n[" + stopped.Count + " files were not searched to the end, because a line is too slow for the pattern: " + String.Join(", ", names) +
          (names.Count < stopped.Count ? " and " + (stopped.Count - names.Count) + " more" : "") + "]";
      }
      return (groups.Count == 0 ? "NO_MATCHES in " + (files.Count - skipped - stopped.Count) + " files searched to the end" : Fill(groups, "matching lines in " + groups.Count + " files", "narrow the pattern, subPath or glob, or read those lines")) + note;
    }

    public string List(string subPath, string glob) {
      int skip = Relative(subPath).Length;
      if (skip > 0) { skip++; }
      List<Group> groups = Select(subPath, glob).GroupBy(e => {
        int slash = e.Path.Length > skip ? e.Path.IndexOf('/', skip) : -1;
        return slash < 0 ? "files directly here" : e.Path.Substring(0, slash);
      }).Select(g => { Group group = new Group { Name = g.Key, Total = g.Count() }; group.Lines.AddRange(g.Select(e => e.Path)); return group; }).ToList();
      return groups.Count == 0 ? "NO_FILES" : Fill(groups, "files", "narrow subPath or glob");
    }

    // One request, without its line end; null at the end of the input. A
    // request above the limit is read to its end and refused.
    public static string ReadRequest(Stream input) {
      using (MemoryStream request = new MemoryStream()) {
        long size = 0;
        int next;
        while ((next = input.ReadByte()) >= 0 && next != 10) { if (++size <= MaxRequestBytes) { request.WriteByte((byte)next); } }
        if (next < 0 && size == 0) { return null; }
        if (size > MaxRequestBytes) { throw new InvalidDataException("the request exceeds the size limit"); }
        return new UTF8Encoding(false, true).GetString(request.ToArray());
      }
    }
  }
}
'@

function Send-CrgMcpMessage {
  param([AllowNull()][object]$Id, [string]$Member, [object]$Value)
  $json = ConvertTo-Json -InputObject ([ordered]@{ jsonrpc = '2.0'; id = $Id; $Member = $Value }) -Depth 16 -Compress
  $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json + "`n")
  $stdout.Write($bytes, 0, $bytes.Length)
  $stdout.Flush()
}

function Get-CrgMcpArgument {
  param([AllowNull()][object]$Arguments, [string]$Name, [type]$Type, [object]$Default)
  $member = if ($null -ne $Arguments) { $Arguments.PSObject.Properties[$Name] }
  if ($null -eq $member) { return $Default }
  $value = $member.Value
  if ($Type -eq [long] -and $value -is [int]) { $value = [long]$value }
  if ($value -isnot $Type) { throw "argument '$Name' must be of type $($Type.Name)" }
  return $value
}

function Invoke-CrgMcpTool {
  param([string]$Name, [AllowNull()][object]$Arguments)
  $subPath = Get-CrgMcpArgument $Arguments 'subPath' ([string]) ''
  $glob = Get-CrgMcpArgument $Arguments 'glob' ([string]) ''
  if ([string]::Equals($Name, 'read_file', [StringComparison]::Ordinal)) {
    $path = Get-CrgMcpArgument $Arguments 'path' ([string]) ''
    $rawOffset = Get-CrgMcpArgument $Arguments 'rawOffset' ([long]) $null
    $rawLength = Get-CrgMcpArgument $Arguments 'rawLength' ([long]) $null
    if ($null -ne $rawOffset -or $null -ne $rawLength) {
      return $server.ReadRaw($path, $(if ($null -eq $rawOffset) { 0 } else { $rawOffset }), $(if ($null -eq $rawLength) { 4096 } else { $rawLength }))
    }
    return $server.Read($path, (Get-CrgMcpArgument $Arguments 'startLine' ([long]) 1), (Get-CrgMcpArgument $Arguments 'endLine' ([long]) ([long]::MaxValue)),
      (Get-CrgMcpArgument $Arguments 'charOffset' ([long]) 0))
  }
  if ([string]::Equals($Name, 'grep_files', [StringComparison]::Ordinal)) {
    return $server.Grep((Get-CrgMcpArgument $Arguments 'pattern' ([string]) ''), $subPath, $glob,
      (Get-CrgMcpArgument $Arguments 'caseSensitive' ([bool]) $true), (Get-CrgMcpArgument $Arguments 'literal' ([bool]) $false))
  }
  if ([string]::Equals($Name, 'list_files', [StringComparison]::Ordinal)) { return $server.List($subPath, $glob) }
  throw "unknown tool '$Name'"
}

function New-CrgMcpToolEntry {
  param([string]$Name, [string]$Description, [string[]]$Required, [System.Collections.IDictionary]$Properties)
  $schema = @{ type = 'object'; properties = @{} }
  if ($Required) { $schema.required = $Required }
  foreach ($key in $Properties.Keys) { $schema.properties[$key] = @{ type = $Properties[$key][0]; description = $Properties[$key][1] } }
  return @{ name = $Name; description = $Description; inputSchema = $schema }
}

$subPathText = 'Optional file or folder inside the review folder (for example REVIEW_SRC/scripts).'
$globText = 'Optional wildcard filter on the file name or the relative path (for example *.ps1 or REVIEW_SRC/**/*.md).'
$tools = @(
  (New-CrgMcpToolEntry 'read_file' 'Reads a file of the review folder (DIFF.patch, evidence files, REVIEW_SRC/) with line numbers, after a line with its BOM, line ends and final newline. An answer holds one page of about 8 KB; its first line names the next pages of the requested range, so that all needed pages can be requested together in one turn, and where to go on after the last page named.' @('path') ([ordered]@{
    path = @('string', 'Path relative to the review folder (for example DIFF.patch or REVIEW_SRC/scripts/paired-governance.psm1).')
    startLine = @('integer', 'First line, counted from 1 (default 1).')
    endLine = @('integer', 'Last line, inclusive (default: the last line of the file).')
    charOffset = @('integer', 'Characters of startLine to skip, for a line longer than a page (default 0).')
    rawOffset = @('integer', 'First byte, counted from 0, for the bytes of a text or binary file as hexadecimal digits.')
    rawLength = @('integer', 'Number of bytes for rawOffset (default 4096).')
  })),
  (New-CrgMcpToolEntry 'grep_files' 'Searches the lines of the UTF-8 files of the review folder. An answer holds one page of about 8 KB; its first line counts the matching lines, also those that did not fit, for each file as far as there is room for names.' @('pattern') ([ordered]@{
    pattern = @('string', 'Regular expression (.NET), or literal text with literal=true.')
    subPath = @('string', $subPathText)
    glob = @('string', $globText)
    caseSensitive = @('boolean', 'Default true.')
    literal = @('boolean', 'Take the pattern as literal text (default false).')
  })),
  (New-CrgMcpToolEntry 'list_files' 'Lists the files of the review folder. An answer holds one page of about 8 KB; its first line counts the files, also those that did not fit, for each folder as far as there is room for names.' @() ([ordered]@{
    subPath = @('string', $subPathText)
    glob = @('string', $globText)
  }))
)

$server = [CrgGeminiMcp.SnapshotServer]::new($ReviewRoot, $InventoryPath, $InventorySha256)
$stdin = [IO.BufferedStream]::new([Console]::OpenStandardInput())
$stdout = [Console]::OpenStandardOutput()

while ($true) {
  $id = $null
  try {
    $text = [CrgGeminiMcp.SnapshotServer]::ReadRequest($stdin)
    if ($null -eq $text) { break }
    if ($text.Trim().Length -eq 0) { continue }
    $request = ConvertFrom-Json -InputObject $text
    if ($request -isnot [System.Management.Automation.PSCustomObject] -or $request.method -isnot [string]) { throw 'the request is not a JSON-RPC object with a method' }
  } catch {
    Send-CrgMcpMessage $null 'error' @{ code = -32600; message = "Invalid request: $($_.Exception.Message)" }
    continue
  }
  # A message without an id is a notification and gets no answer.
  if ($null -eq $request.PSObject.Properties['id']) { continue }
  $id = $request.id
  $method = $request.method
  if ([string]::Equals($method, 'initialize', [StringComparison]::Ordinal)) {
    Send-CrgMcpMessage $id 'result' @{ protocolVersion = '2025-06-18'; capabilities = @{ tools = @{} }; serverInfo = @{ name = 'crg_search'; version = '2.0.0' } }
  } elseif ([string]::Equals($method, 'ping', [StringComparison]::Ordinal)) {
    Send-CrgMcpMessage $id 'result' @{}
  } elseif ([string]::Equals($method, 'tools/list', [StringComparison]::Ordinal)) {
    Send-CrgMcpMessage $id 'result' @{ tools = $tools }
  } elseif ([string]::Equals($method, 'tools/call', [StringComparison]::Ordinal)) {
    try {
      $text = [string](Invoke-CrgMcpTool $request.params.name $request.params.arguments)
      $isError = $false
    } catch {
      $cause = $_.Exception
      while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
      $text = "ERROR: $($cause.Message)"
      $isError = $true
    }
    Send-CrgMcpMessage $id 'result' @{ content = @(@{ type = 'text'; text = $text }); isError = $isError }
  } else {
    Send-CrgMcpMessage $id 'error' @{ code = -32601; message = "Method not found: $method" }
  }
}
