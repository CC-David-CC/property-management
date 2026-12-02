BEGIN;

-- Older named projects can have authoritative native rows attached to an
-- opaque Files edition. Register their existing app identity for cleanup.
INSERT INTO webos_files.preview_item(subject,id,app)
SELECT DISTINCT n.owner_subject,n.item,'property-management'
FROM webos_property.native_revision n
JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(n.owner_subject,n.item,n.ordinal)
WHERE r.codec IS NULL
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION webos_property.import_revision(owner_id text,file_id uuid,version_number bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text:=convert_from(webos_files.revision_bytes(owner_id,file_id,version_number),'UTF8');
BEGIN
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN
        RAISE EXCEPTION 'Invalid project JSON' USING ERRCODE='22023';
    END IF;
    PERFORM webos_property.load_snapshot(owner_id,file_id,version_number,raw::jsonb);
    INSERT INTO webos_files.preview_item VALUES(owner_id,file_id,'property-management') ON CONFLICT DO NOTHING;
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Property Management project: %',SQLERRM USING ERRCODE='22023';
END;
$$;

-- Compare the typed facts of the requested snapshot only. The full export
-- views reconstruct whole books and are too expensive inside the Files lock.
CREATE FUNCTION webos_property.business_evidence(edition bigint) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog SET jit=off AS $$
    WITH books AS MATERIALIZED (
        SELECT b.book,b.local_id,b.currency FROM webos_property.book b WHERE b.snapshot=edition
    ), typed AS (
        SELECT l.book,l.collection,l.id,jsonb_build_array(to_jsonb(l)-'book',
            (SELECT jsonb_agg(to_jsonb(s)-'book' ORDER BY s.position) FROM webos_property.lease_space s
              WHERE (s.book,s.lease)=(l.book,l.id)),
            (SELECT jsonb_agg(to_jsonb(g)-'book' ORDER BY g.position) FROM webos_property.lease_guarantee g
              WHERE (g.book,g.lease)=(l.book,l.id)),
            (SELECT jsonb_agg(to_jsonb(t)-'book' ORDER BY t.position) FROM webos_property.lease_tenant t
              WHERE (t.book,t.lease)=(l.book,l.id)),
            (SELECT jsonb_agg(to_jsonb(c)-'book' ORDER BY c.position) FROM webos_property.recurring_charge c
              WHERE (c.book,c.lease)=(l.book,l.id))) AS details
        FROM books JOIN webos_property.lease_terms l USING(book)
        WHERE l.draft IS DISTINCT FROM true
        UNION ALL
        SELECT p.book,p.collection,p.id,jsonb_build_array(to_jsonb(p)-'book',
            (SELECT jsonb_agg(to_jsonb(l)-'book' ORDER BY l.position) FROM webos_property.posting_line l
              WHERE (l.book,l.posting)=(p.book,p.id)),
            (SELECT to_jsonb(v)-'book' FROM webos_property.vendor_bill v WHERE (v.book,v.bill)=(p.book,p.id)),
            (SELECT to_jsonb(v)-'book' FROM webos_property.vendor_payment v WHERE (v.book,v.payment)=(p.book,p.id)),
            (SELECT jsonb_agg(to_jsonb(a)-'book' ORDER BY a.position) FROM webos_property.bill_allocation a
              WHERE (a.book,a.payment)=(p.book,p.id)),
            (SELECT jsonb_agg(to_jsonb(a)-'book' ORDER BY a.line_position) FROM webos_property.bill_allocation_line a
              WHERE (a.book,a.payment)=(p.book,p.id)))
        FROM books JOIN webos_property.posting p USING(book)
        UNION ALL
        SELECT s.book,s.collection,s.id,jsonb_build_array(to_jsonb(s)-'book',
            (SELECT jsonb_agg(to_jsonb(c)-'book' ORDER BY c.position) FROM webos_property.reconciliation_selection c
              WHERE (c.book,c.reconciliation)=(s.book,s.id)))
        FROM books JOIN webos_property.bank_reconciliation s USING(book)
        WHERE s.status='reconciled'
        UNION ALL
        SELECT j.book,j.collection,j.id,
            (SELECT jsonb_agg(to_jsonb(e)-'book' ORDER BY e.field,e.position) FROM webos_property.record_list_entry e
             WHERE (e.book,e.collection,e.record_id)=(j.book,j.collection,j.id))
        FROM books JOIN webos_property.record j USING(book)
        WHERE j.collection='workOrders' AND j.remainder->>'status' IN ('completed','cancelled')
    )
    SELECT encode(sha256(convert_to(jsonb_agg(jsonb_build_array(b.local_id,b.currency,r.collection,r.id,r.remainder,t.details,
        (SELECT jsonb_agg(jsonb_build_array(a.position,a.path,f.digest,a.metadata) ORDER BY a.position)
         FROM webos_property.attachment_ref a JOIN webos_property.attachment f USING(book,path)
         WHERE (a.book,a.collection,a.record_id)=(r.book,r.collection,r.id)))
        ORDER BY b.local_id,r.collection,r.id)::text,'UTF8')),'hex')
    FROM typed t JOIN books b USING(book)
    JOIN webos_property.record r ON (r.book,r.collection,r.id)=(t.book,t.collection,t.id)
$$;
REVOKE ALL ON FUNCTION webos_property.business_evidence(bigint) FROM PUBLIC;

CREATE VIEW webos_property.receipt_editions AS
WITH boundaries AS (
    SELECT n.owner_subject,n.item,n.ordinal,webos_property.business_evidence(n.snapshot) AS evidence,
           lag(webos_property.business_evidence(n.snapshot)) OVER (
               PARTITION BY n.owner_subject,n.item ORDER BY n.ordinal) AS previous
    FROM webos_property.native_revision n
)
SELECT owner_subject AS subject,item,ordinal FROM boundaries WHERE evidence IS DISTINCT FROM previous
UNION
SELECT c.owner_subject,c.item,r.ordinal
FROM webos_property.completion c JOIN webos_files.revision r
  ON (r.subject,r.id)=(c.owner_subject,c.item) AND r.ordinal IN (c.ordinal,c.ordinal-1)
UNION
SELECT p.owner_subject,p.item,e.ordinal
FROM webos_teams.project p JOIN webos_accounting.route a
  ON (p.business,p.project)=(a.business,a.source_project)
JOIN webos_accounting.event e USING(route)
WHERE p.kind='property-management'
UNION
SELECT p.owner_subject,p.item,a.starting_ordinal
FROM webos_teams.project p JOIN webos_accounting.route a
  ON (p.business,p.project)=(a.business,a.source_project)
WHERE p.kind='property-management'
  AND EXISTS(SELECT FROM webos_accounting.source_decision d WHERE d.route=a.route);
REVOKE ALL ON webos_property.receipt_editions FROM PUBLIC;

CREATE FUNCTION webos_property.release_unused_posting_routes() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE routes uuid[];
BEGIN
    IF NOT EXISTS(SELECT FROM webos_files.retired_home h WHERE h.subject=OLD.owner_subject) THEN RETURN OLD; END IF;
    SELECT array_agg(r.route) INTO routes FROM webos_accounting.route r
    WHERE (r.business,r.source_project)=(OLD.business,OLD.project) AND r.purpose IN ('rent','vendor')
      AND NOT EXISTS(SELECT FROM webos_accounting.event e WHERE e.route=r.route)
      AND NOT EXISTS(SELECT FROM webos_accounting.source_decision d WHERE d.route=r.route);
    DELETE FROM webos_accounting.account_mapping WHERE route=ANY(routes);
    DELETE FROM webos_accounting.route WHERE route=ANY(routes);
    RETURN OLD;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.release_unused_posting_routes() FROM PUBLIC;
CREATE TRIGGER release_unused_property_routes BEFORE DELETE ON webos_teams.project
FOR EACH ROW WHEN (OLD.kind='property-management') EXECUTE FUNCTION webos_property.release_unused_posting_routes();

CREATE FUNCTION webos_property.purge_unreferenced_editions(who text,file_id uuid,protected bigint[])
RETURNS TABLE(ordinals bigint[],attachments text[],pending boolean)
LANGUAGE plpgsql SET search_path=pg_catalog SET jit=off AS $$
DECLARE snapshots bigint[]; books bigint[];
BEGIN
    IF NOT EXISTS(SELECT FROM webos_files.retired_home h WHERE h.subject=who) THEN
        RAISE EXCEPTION 'Property cleanup requires a retired Files home' USING ERRCODE='42501';
    END IF;
    DELETE FROM webos_property.assignment a USING webos_teams.project p
    WHERE (p.business,p.project,p.owner_subject,p.item)=(a.business,a.project,who,file_id)
      AND NOT EXISTS(
          SELECT FROM webos_property.completion c JOIN webos_files.revision r
            ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
          WHERE (c.owner_subject,c.item,c.book,c.work_order,r.actor)=(who,file_id,a.book,a.work_order,a.worker));
    DELETE FROM webos_teams.project_grant g USING webos_teams.project p
    WHERE (p.business,p.project,p.owner_subject,p.item)=(g.business,g.project,who,file_id)
      AND g.command='property-management.complete-work-order'
      AND NOT EXISTS(SELECT FROM webos_property.assignment a
                     WHERE (a.business,a.project,a.worker)=(g.business,g.project,g.subject));
    SELECT array_agg(r.ordinal ORDER BY r.ordinal),array_agg(n.snapshot)
    INTO ordinals,snapshots
    FROM webos_files.revision r LEFT JOIN webos_property.native_revision n
      ON (n.owner_subject,n.item,n.ordinal)=(r.subject,r.id,r.ordinal)
    WHERE (r.subject,r.id)=(who,file_id) AND NOT r.ordinal=ANY(protected);
    pending:=false;
    IF ordinals IS NULL THEN RETURN NEXT; RETURN; END IF;
    SELECT array_agg(b.book) INTO books FROM webos_property.book b WHERE b.snapshot=ANY(snapshots);

    DELETE FROM webos_property.attachment_ref WHERE book=ANY(books);
    WITH removed AS (
        DELETE FROM webos_property.attachment WHERE book=ANY(books) RETURNING digest
    ) SELECT array_agg(DISTINCT digest) INTO attachments FROM removed;
    DELETE FROM webos_property.reconciliation_selection WHERE book=ANY(books);
    DELETE FROM webos_property.bank_reconciliation WHERE book=ANY(books);
    DELETE FROM webos_property.bill_allocation_line WHERE book=ANY(books);
    DELETE FROM webos_property.bill_allocation WHERE book=ANY(books);
    DELETE FROM webos_property.vendor_payment WHERE book=ANY(books);
    DELETE FROM webos_property.vendor_bill WHERE book=ANY(books);
    DELETE FROM webos_property.posting_line WHERE book=ANY(books);
    DELETE FROM webos_property.posting WHERE book=ANY(books);
    DELETE FROM webos_property.lease_guarantee WHERE book=ANY(books);
    DELETE FROM webos_property.lease_tenant WHERE book=ANY(books);
    DELETE FROM webos_property.recurring_charge WHERE book=ANY(books);
    WITH removed_spaces AS (
        DELETE FROM webos_property.lease_space WHERE book=ANY(books)
    ) DELETE FROM webos_property.lease_terms WHERE book=ANY(books);
    DELETE FROM webos_property.unit WHERE book=ANY(books);
    DELETE FROM webos_property.ownership WHERE book=ANY(books);
    DELETE FROM webos_property.property WHERE book=ANY(books);
    DELETE FROM webos_property.contact WHERE book=ANY(books);
    DELETE FROM webos_property.budget_month WHERE book=ANY(books);
    DELETE FROM webos_property.budget_line WHERE book=ANY(books);
    DELETE FROM webos_property.record_list_entry WHERE book=ANY(books);
    DELETE FROM webos_property.record_list WHERE book=ANY(books);
    DELETE FROM webos_property.book_list_entry WHERE book=ANY(books);
    DELETE FROM webos_property.book_list WHERE book=ANY(books);
    DELETE FROM webos_property.record WHERE book=ANY(books);
    DELETE FROM webos_property.collection WHERE book=ANY(books);
    DELETE FROM webos_property.active_book WHERE snapshot=ANY(snapshots);
    DELETE FROM webos_property.book WHERE book=ANY(books);
    DELETE FROM webos_property.native_revision WHERE snapshot=ANY(snapshots);
    RETURN NEXT;
END;
$$;

CREATE FUNCTION webos_property.purge_private_project(who text,file_id uuid) RETURNS text[]
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS(SELECT FROM webos_property.receipt_editions d WHERE (d.subject,d.item)=(who,file_id)) THEN
        RAISE EXCEPTION 'Accepted Property Management evidence must be retained' USING ERRCODE='23503';
    END IF;
    RETURN (SELECT r.attachments FROM webos_property.purge_unreferenced_editions(who,file_id,'{}') r);
END;
$$;
REVOKE ALL ON FUNCTION webos_property.purge_private_project(text,uuid),
    webos_property.purge_unreferenced_editions(text,uuid,bigint[]) FROM PUBLIC;
INSERT INTO webos_files.private_project_cleanup(app,function_schema,function_name,edition_function,receipt_editions,capture_full_project)
VALUES('property-management','webos_property','purge_private_project','purge_unreferenced_editions',
       'webos_property.receipt_editions',false);

-- Snapshot the pre-retirement eligibility of the work command before the
-- owner is disabled. This stores one listing label and no project payload.
CREATE TABLE webos_property.retired_work_scope (
    business uuid, project uuid, label text NOT NULL, PRIMARY KEY(business,project),
    FOREIGN KEY(business,project) REFERENCES webos_property.project_identity ON DELETE CASCADE
);
ALTER TABLE webos_property.retired_work_scope ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON webos_property.retired_work_scope FROM PUBLIC;

CREATE FUNCTION webos_property.capture_retired_work_scope() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS(SELECT FROM webos_ledger.retired r WHERE r.subject=NEW.subject)
        OR NOT webos_teams.available_to(NEW.subject)
        OR NOT webos_files.app_available_to('property-management',NEW.subject)
        OR NOT webos_property.native_available_to(NEW.subject) THEN
        RETURN NULL;
    END IF;
    PERFORM FROM webos_files.home h JOIN webos_files.home_permission hp USING(subject)
    WHERE h.subject=NEW.subject AND h.enabled AND h.state='ready' AND hp.operation='read' AND hp.allowed
    FOR SHARE OF h,hp;
    IF NOT FOUND THEN RETURN NULL; END IF;

    INSERT INTO webos_property.retired_work_scope
    SELECT p.business,p.project,e.label
    FROM webos_property.project_identity i JOIN webos_teams.project p USING(business,project)
    JOIN webos_property.current_work_book e ON (e.subject,e.id)=(p.owner_subject,p.item)
    JOIN webos_teams.member m ON (m.business,m.subject,m.role)=(p.business,p.owner_subject,'manager')
    WHERE p.kind='property-management' AND p.owner_subject=NEW.subject
      AND EXISTS(SELECT FROM webos_property.completion c
                 WHERE (c.owner_subject,c.item)=(p.owner_subject,p.item))
    ON CONFLICT DO NOTHING;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.capture_retired_work_scope() FROM PUBLIC;
CREATE TRIGGER capture_retired_property_work AFTER INSERT ON webos_management.am_retiring
FOR EACH ROW EXECUTE FUNCTION webos_property.capture_retired_work_scope();

CREATE VIEW webos_property.retired_work_receipt AS
SELECT s.business,s.project,s.label,a.worker,c.item,c.ordinal,c.book,c.work_order,c.completed_on,
       job.remainder->>'title' AS title
FROM webos_property.retired_work_scope s
JOIN webos_teams.project p USING(business,project)
JOIN webos_property.completion c ON (c.owner_subject,c.item)=(p.owner_subject,p.item)
JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
JOIN webos_property.assignment a ON (a.business,a.project,a.book,a.work_order,a.worker)=
    (s.business,s.project,c.book,c.work_order,r.actor)
JOIN webos_property.native_revision n ON (n.owner_subject,n.item,n.ordinal)=(c.owner_subject,c.item,c.ordinal)
JOIN webos_property.book b ON (b.snapshot,b.local_id)=(n.snapshot,c.book)
JOIN webos_property.record job ON (job.book,job.collection,job.id)=(b.book,'workOrders',c.work_order)
JOIN webos_teams.project_grant g ON (g.business,g.project,g.subject,g.command)=
    (a.business,a.project,a.worker,'property-management.complete-work-order')
JOIN webos_teams.member m ON (m.business,m.subject)=(a.business,a.worker);
REVOKE ALL ON webos_property.retired_work_receipt FROM PUBLIC;

CREATE OR REPLACE FUNCTION webos_property.list_assignments() RETURNS TABLE(business uuid,business_name text,project uuid,
    file_name text,book text,work_order text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.actor('read');
BEGIN
    RETURN QUERY
    WITH visible AS (
        SELECT b.id,b.name,p.project,entry.label,j.book,j.work_order
        FROM webos_property.assignment j JOIN webos_teams.project p USING(business,project)
        JOIN webos_teams.business b ON b.id=p.business
        JOIN webos_property.current_work_book entry ON (entry.subject,entry.id)=(p.owner_subject,p.item)
        JOIN webos_teams.project_grant g ON (g.business,g.project,g.subject)=(j.business,j.project,j.worker)
        JOIN webos_teams.member m ON (m.business,m.subject)=(p.business,p.owner_subject)
        JOIN webos_files.home h ON h.subject=p.owner_subject JOIN webos_files.home_permission hp ON hp.subject=h.subject
        WHERE j.worker=who AND g.command='property-management.complete-work-order' AND m.role='manager'
          AND webos_teams.available_to(p.owner_subject) AND h.enabled AND h.state='ready'
          AND hp.operation='read' AND hp.allowed
        UNION
        SELECT b.id,b.name,r.project,r.label,r.book,r.work_order
        FROM webos_property.retired_work_receipt r JOIN webos_teams.business b ON b.id=r.business
        WHERE r.worker=who AND webos_files.preview_available('property-management')
    )
    SELECT v.id,v.name,v.project,v.label,v.book,v.work_order FROM visible v
    ORDER BY v.id,v.project,v.book,v.work_order;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.open_work(team uuid,target uuid,book_id text,job text)
RETURNS TABLE(revision text,title text,status text,completed_on text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.actor('read'); entry webos_property.current_work_book; doc jsonb; row_data jsonb;
BEGIN
    IF webos_files.preview_available('property-management') THEN
        RETURN QUERY
        SELECT r.item::text||'.'||r.ordinal,r.title,'completed'::text,to_char(r.completed_on,'YYYY-MM-DD')
        FROM webos_property.retired_work_receipt r
        JOIN webos_teams.project_grant g ON (g.business,g.project,g.subject,g.command)=
            (r.business,r.project,r.worker,'property-management.complete-work-order')
        JOIN webos_teams.member m ON (m.business,m.subject)=(r.business,r.worker)
        WHERE (r.business,r.project,r.book,r.work_order,r.worker)=(team,target,book_id,job,who)
        ORDER BY r.ordinal DESC LIMIT 1 FOR SHARE OF g,m;
        IF FOUND THEN RETURN; END IF;
    END IF;
    entry:=webos_property.assigned_work_book(team,target,book_id,job);
    doc:=webos_property.work_document(entry);
    PERFORM webos_property.check_identity(team,target,doc);
    row_data:=doc#>webos_property.job_path(doc,book_id,job);
    RETURN QUERY SELECT entry.id::text||'.'||entry.ordinal::text,row_data->>'title',row_data->>'status',row_data->>'completedOn';
END;
$$;

COMMIT;
