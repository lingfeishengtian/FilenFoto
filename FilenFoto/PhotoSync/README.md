#  PhotoSync Documentation

## Concurrency

Swift fundamentally uses a non-blocking approach to concurrency. This means that the classic producer/consumer model needs to be morphed a little bit to work without blocking threads in order to conform to the Swift concurrency model.

## Recovering an interrupted sync

Core Data records the plan in the existing schema. A single save updates the
source metadata, adds new resources with their SHA-256 hashes, and marks
superseded resources for deletion. The local asset UUID names the Filen folder.
Each local resource UUID names one immutable upload. An absent Filen UUID means
the operation still needs confirmation.

The first attempt can create a folder directly. Retries look for its saved name
under the configured root. When an upload reply was lost, the retry downloads
the matching file to verify its hash before recording the Filen UUID. Multiple
matches or different bytes stop cleanup. If the working folder is gone, exports
are matched by type, original name, and hash so confirmed uploads keep their IDs.

Deletion runs only after all active files have committed Filen IDs. The sync
checks the current Photos revision before cleanup and leaves pending work for
the next sync if the photo changed. A successful listing without a previously
deleted ID allows local cleanup to finish. Unrelated directory entries are left
alone. Existing stores keep their recorded Filen IDs, including legacy random
names. Legacy operations that lost a randomly generated name before persisting
an ID cannot be identified safely and are never swept by name.
