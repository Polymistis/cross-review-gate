# Example project hazards

A project can supply a context and hazard list through `CROSS-REVIEW-VALUES.md`. The following example uses a fictional file importer.

## Project context

The parser reads file headers and payloads. The writer persists complete imports. The parser owns input validation, and the writer owns the commit boundary.

## Project hazards

1. **Truncated input.** When a change reads a declared payload length, compare the declared length with the available bytes before accepting the record. A partial payload accepted as complete can corrupt later reads.
2. **Partial publication.** When a change writes the final output, check that interruption preserves the previous complete file. Opening the final destination before validation can discard the last usable import.
