# Property Management on WebOS

The source is src/property-management and the root MIT license in HeyPuter/everything at 4942b165249ac1bec4109063cee242824877309e. Run npm ci, npm test -- --maxWorkers=2 --testTimeout=30000, and npm run build. The locked package includes local shell assets, Vite chunks and Lucide notices.

The .propertymgmt document contains an app-identified version 1 upstream backup, including the monthly ledger collections, settings and embedded attachment bytes. The loader checks the original backup, record identifiers and property, unit and lease relationships before opening it. webos/index.mjs uses WebOS Desktop and Files. webos/editor.js calls the viewer's mountJsonProject and projectAttachments helpers. Those helpers handle dirty acknowledgements, validated replacement and attachment encoding. The silo owns its associations, bookkeeping, local message drafts, manual rent records, views and backup. Public listings, email delivery, team invitations and payment processing are separate service candidates. Manual bookkeeping overlaps Accounting and Invoicing.

## Physical phone replay

1. Sign in, launch Property Management from Office and create a property with a name, street and unit. Open the unit and add a lease with a tenant, term and monthly rent.
2. Save as a .propertymgmt file in My files. Close and reopen it in a fresh sign-in. Follow the property to its unit and lease and check the saved tenant and rent. Apply a property description edit and save. Close and reopen to check it.
3. With an edit pending, attempt Save as at an occupied filename and confirm both the existing file and pending edit survive.
4. Create another property in Anon. Save and reopen the guest project in the same tab. Check the account and earlier guest files are absent in a fresh guest session.
