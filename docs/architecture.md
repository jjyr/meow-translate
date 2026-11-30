# Architecture

## Design goals

Meow separates ebook structure, translation, job orchestration, persistence,
and presentation. EPUB is the first codec, but the domain layer does not
require every ebook format to expose pages or use ZIP.

The scheduler groups units by XHTML resource and sends consecutive units together. Each resource has an independent conversation.

```mermaid
flowchart LR
    UI["macOS UI"] --> Jobs["JobController"]
    Jobs --> Codec["EbookCodec / EbookSession"]
    Jobs --> Converter["Calibre ebook-convert"]
    Jobs --> Engine["TranslationEngine"]
    Codec --> Workspace["Per-job workspace"]
    Engine --> DeepSeek["DeepSeek Chat API"]
    Engine --> Compatible["OpenAI-compatible API"]
    Engine --> Codex["Codex CLI"]
    Jobs --> History["Persistent job history"]
    Jobs --> Logs["Persistent redacted logs"]
```

## Ebook codec boundary

`EbookCodec` owns format recognition, unpacking, and workspace restoration.
`EbookSession` exposes a stream of semantic `TranslationUnit` values, records
completed translations, and repacks the output.

EPUB is the canonical editable format. DRM-free MOBI and AZW3 input is
converted to an intermediate EPUB with Calibre's local `ebook-convert`
executable. The result can remain EPUB or be converted back to the source
format. Intermediate files remain in the per-job workspace and source files
are never modified.

No API assumes that an ebook has stable pages. A unit is normally a paragraph,
heading, list item, table cell, or other block-level element. The model receives
text with movable markers for inline markup. Long runs are split at text boundaries.

## EPUB fidelity model

Unpacking writes each ZIP entry to disk and records entry order, compression,
mode, OPF metadata, and XHTML resource order. The source XHTML remains
unchanged during translation.

The XHTML segmenter records:

- resource path;
- semantic block type;
- source character offsets;
- SHA-256 source hashes;
- ordered fragment identifiers.

The response carries one JSON object per unit. Meow checks stable IDs, nonempty text,
and inline marker nesting and coverage. It escapes translated text and restores
the original tags and attributes from the source. The repacker walks sorted source offsets and builds each translated range in one pass.

For bilingual output, the repacker leaves each original XHTML block
byte-for-byte unchanged and inserts its translated clone immediately after it.
Inline markup and non-identifier attributes remain intact. The clone omits
`id` and `xml:id` attributes from its root and descendants so the document
does not contain duplicate element identifiers.

The repacker always emits `mimetype` first with no compression. Every untouched
entry is copied from its unpacked payload. OPF IDs, XHTML IDs, attributes,
links, media paths, CSS, fonts, and images are not regenerated.

This is semantic and payload fidelity, not binary ZIP identity. Compression
streams and ZIP metadata may differ after repacking, while every decompressed
untouched entry remains byte-identical.

## Translation boundary

`TranslationEngine` is the only public model boundary:

```dart
abstract interface class TranslationEngine {
  String get id;
  Stream<TranslationEvent> translate(TranslationRequest request);
  void close();
}
```

HTTP and CLI engines use the same JSON Lines protocol. A batch contains contiguous
units within one XHTML resource. The character window adapts to mapping failures,
with an additional estimated output-token budget. Only the valid contiguous prefix
is committed. A failed individual unit blocks later units in its chapter.
Independent chapters can continue in parallel.

The system instructions, language and guidance remain stable within a conversation.
HTTP sends distinct user and assistant messages. CLI backends serialize those turns
to stdin. Pi receives its fixed instructions separately via its system-prompt option. Confirmed source batches and their response lines are replayed on resume.
At approximately 12,000 history tokens a new window keeps the last exchange and up
to 32 previously observed terminology pairs. HTTP usage and CLI event-stream usage are recorded when supplied by the provider. Pi also exposes a USD estimate. The job detail view includes reporting coverage.

## Jobs and recovery

Each source file creates one `TranslationJob` with a unique workspace. Jobs
persist total, completed, and failed unit identifiers together with the
selected output mode. A successful unit is flushed to the translation
transcript and job history before the next unit starts.

```text
queued -> convertingInput -> unpacking -> translating -> repacking
  ^                                          |             |
  |                                          v             v
paused <------------------------------- pause boundary  convertingOutput
  |                                                        |
  +------------------------ resume -------------------------+-> completed

translating -> waitingForAction -> retry failed units -> queued
                         |
                         +-> retranslate all -> queued
                         |
                         +-> abandoned
```

If the app closes during work, the job is restored as `waitingForAction`.
Retrying failed units reopens the existing workspace, skips completed units,
and uses the saved model and guidance with the current provider credentials. Pausing cancels an
active HTTP request or Codex CLI process; conversion and repacking stop at the
next safe phase boundary. Paused jobs remain paused across launches.
Retranslate-all removes the prior transcript and workspace. Abandoning removes
the temporary workspace after in-flight work stops.

Active workspaces live in Application Support rather than the purgeable cache.
If a workspace is nevertheless missing or damaged, Meow clears all persisted
unit progress before translating again. On every restore it verifies that each
persisted completion identifier is present in the translation transcript; it
never trusts job progress without its overlay record. Completed and abandoned
workspaces are deleted. An unfinished workspace from the legacy cache location
is atomically moved, or staged and copied across filesystems, before recovery
so paid translations are not discarded during upgrade.

The append-only translation transcript is repaired before it is read. A valid
final JSON record without a newline is completed; an invalid, unterminated
tail record is truncated back to the previous newline. Malformed records that
were fully terminated still fail validation.

`abandoned` is a monotonic terminal state. Repository updates reject stale
worker snapshots that attempt to replace it, and the controller reloads the
current job after asynchronous translation and repacking operations.

The source file and output directory are stored as macOS security-scoped
bookmarks. Meow resolves and starts access only while unpacking or repacking,
then releases it. This lets a queued or retried job recover sandbox access
after relaunch. Legacy jobs without bookmarks ask the user to add the book
again.

Output names are reserved with an exclusive hidden lock. Repacking writes to a
hidden staging file on the same filesystem as the destination, while the final
`.epub` path remains absent. A complete ZIP is atomically renamed into place.
The reservation path is persisted, and its marker contains the owner job ID.
Startup may delete an interrupted final output only while that marker still
matches the recovering job. Failure and cancellation remove the marker and
immediately persist a cleared output path, so an older job can never delete a
newer job's file after the friendly name is reused. Concurrent books with the
same basename receive different numbered paths.

Remembered output paths are usable only with a matching security-scoped
bookmark. A legacy configuration without one leaves the field empty and asks
the user to choose the folder again.

## Storage

- `config.json`: last-used options, bilingual output preference, and provider
  configuration.
- `jobs.json`: provider, security-scoped bookmarks, persistent job history,
  output mode, and unit states. It never contains API keys or model
  configuration.
- `workspaces/<job-id>`: persistent in-progress source copy, unpacked entries,
  manifest, transcript, and patched XHTML. Removed at terminal completion or
  abandonment.
- `logs/<job-id>.jsonl`: persistent lifecycle log. It excludes source content
  and redacts configured API keys and bearer credentials.

Configuration and job files are written atomically with mode `0600` on macOS
and Linux. Job writes are serialized from immutable snapshots so concurrent
workers cannot share a temporary rename target. API keys are read from the
current `config.json` only when a job runs; authorization headers are never
written to job history or translation transcripts.
