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
