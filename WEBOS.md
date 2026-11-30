# Property Management on WebOS

The source is src/property-management and the root MIT license in HeyPuter/everything at 4942b165249ac1bec4109063cee242824877309e. Run npm ci, npm test -- --maxWorkers=2 --testTimeout=30000, and npm run build. The locked package includes local shell assets, Vite chunks and Lucide notices.

The .propertymgmt document contains an app-identified version 1 upstream backup, including the monthly ledger collections, settings and embedded attachment bytes. The loader checks the original backup, record identifiers and property, unit and lease relationships before opening it. webos/index.mjs uses WebOS Desktop and Files. webos/editor.js calls the viewer's mountJsonProject and projectAttachments helpers. Those helpers handle dirty acknowledgements, validated replacement and attachment encoding. The silo owns its associations, bookkeeping, local message drafts, manual rent records, views and backup. Public listings, email delivery, team invitations and payment processing are separate service candidates. Manual bookkeeping overlaps Accounting and Invoicing.

## Physical phone replay

1. Sign in, launch Property Management from Office and create a property with a name, street and unit. Open the unit and add a lease with a tenant, term and monthly rent.
2. Save as a .propertymgmt file in My files. Close and reopen it in a fresh sign-in. Follow the property to its unit and lease and check the saved tenant and rent. Apply a property description edit and save. Close and reopen to check it.
3. With an edit pending, attempt Save as at an occupied filename and confirm both the existing file and pending edit survive.
4. Create another property in Anon. Save and reopen the guest project in the same tab. Check the account and earlier guest files are absent in a fresh guest session.

## Assigned maintenance in the PostgreSQL rehearsal

Team maintenance uses the same WebOS signed request and Files revision as the owner’s saved project. It requires the PostgreSQL Files and admission gateway, Storage migrations 015–016, this app’s two server migrations and explicit test-account enrollment. Owners open a saved project, create a business, add the worker’s immutable account ID and assign a work order. Workers open Team maintenance from the launcher, choose their assignment, enter the completion date and save. On a conflict or removal the date stays in the form and the worker can save a private text draft in My files.

The worker sees the selected work order’s title, status, completion date and source revision. The server applies the supported completion transition to that row. The rest of the native project keeps its semantic contents, including attachments, other jobs and financial entries. A receipt references the accepted Files revision and its actor. Repeating an already accepted submission against its immediate predecessor returns that revision once. The owner’s existing private project workflow and guest temporary Files remain available.

The native identity is determined by the business and bound Files project. Each assignment relates one business project, native book, work order and member. Reconstructing assignments uses that full key. Multiple workers assigned to one job and different assignments in other books are independent. A completion fact is determined by its Files revision. The accepted revision supplies the worker identity and acceptance time. The assigned-work projection implements one maintenance command. General project reconstruction from normalized lease, property and accounting facts is a later qualification checkpoint.

## Native PostgreSQL project files

With Storage migrations 017–018, apply this app’s migrations 003–004 and enroll designated immutable subjects using the migration role and `webos_property.enable_native(subject)`. Enrollment imports each current native project atomically. Subsequent Files uploads, saves, Save As, renames into the native extension and accepted team completions pass through the same database transaction. The signed gateway discovers the reader on startup. Set `WEBOS_PROPERTY_PROJECTS=1` to require these migrations when starting the package.

Each accepted revision owns its books and their order. Local identities repeat across books and across private copies. A record is keyed by book, collection and local ID, with a second key for its array position. A unit determines its property. A lease points to that unit and has ordered tenants and independent recurring charges. Each recurring charge references its account and carries an exact amount in hundredths, its due day and its applicable dates. Ownership percentages, party email addresses, telephone numbers, attachment references and posting lines each have their own relations. Posting lines reference an account in the same book and must sum to zero. The native file map is rebuilt from content-addressed attachment bytes. Unconverted parts of records and book settings are retained for subsequent domain migrations.

`webos_property.export_snapshot` rebuilds the native document from these relations. Runtime access goes through a private Files path, session and accepted revision. When downloading a revision, Storage uses its archived wire formatting to preserve whitespace, object order and equivalent JSON spellings. It emits the database values and verifies the entire output against the accepted digest before release. Workers with a maintenance assignment get only the existing scoped work-order view.

The server supports the current native lease model with one primary unit per lease. The app’s multi-space editor, conditional guarantee terms, posting destinations and independently verified business approvals have separate acceptance workflows. See `server/tests/native_projects.py` for transaction-local SQL checks against a disposable copy of the synthetic team checkpoint.
