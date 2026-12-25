# Open Duplicate Project on Cmd-D (`com.pavel.duplicate-open`)

Splices ▸ **Open Duplicate Project on Cmd-D** (checkbox, default ON)

When you duplicate a project from the browser with `Cmd-D` (`Edit ▸ Duplicate`), Final Cut creates the copy but leaves the old project open. This plugin opens the new duplicate project in the timeline automatically.

How it works:
- hooks `+[FFLibraryTask prepareMove:to:options:copy:isSnapshot:moveLibrary:error:]` (the common FCP path for project duplicates; same path RoleBus uses);
- only reacts to project copies (`copy:YES`, `isSnapshot:NO`, `moveLibrary:NO`, source contains a project);
- captures the destination library's projects before the copy, waits for the task to finish, finds the new project(s) not present before, and calls `-[PEEditorContainerModule loadEditorForSequence:]` with the new sequence;
- clip/title duplicates do not create project copies through `prepareMove` and are unaffected;
- toggle is stored in `settings.json` (default enabled); log in `duplicateopen.log`.

Debug RPC:
- `duplicateopen.status` — enabled, hooked, hookHits, pending;
- `duplicateopen.setEnabled` — `{enabled:true|false}`.

Install: `./install.sh`, then restart FCP.
