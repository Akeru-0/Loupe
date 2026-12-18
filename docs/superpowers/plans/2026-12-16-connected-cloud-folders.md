# Connected cloud folders: plan

Design: ../specs/2026-12-15-connected-cloud-folders-design.md. Test first; tests use temporary folders and fakes.

1. Index: migration v14, `photo.connectedFolder`, name dates, durable records. Check: damaged, newer, missing file.
2. `ConnectedFolderAccess` and the scan: new, changed, gone, doubted, unavailable, 50,000 files. Check: ratings survive all.
3. Views: scopes, search, Show in Library, shown once. Check: one test per row of the table.
4. Edits go to the records; move, duplicate, delete are refused; backup, dry run, favorites folder, duplicates, card
   imports and Finder tags leave connected photos out. Check: one test each.
5. Previews, originals cache, Copy to Library. Check: failures, costly previews, limit, photos in use, free names.
6. App: settings, sidebar, icon, queue, menus, watching. Check: model tests.
7. The folder is unchanged after running every feature (recording fake), FEATURES.md, full suite three times, build.
