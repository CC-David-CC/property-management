BEGIN;

-- The owning codec validates and generates the export before Files accepts it.
ALTER TABLE webos_property.native_revision ALTER CONSTRAINT native_revision_owner_subject_item_ordinal_fkey
    DEFERRABLE INITIALLY DEFERRED;

CREATE FUNCTION webos_property.load_snapshot(owner_id text,file_id uuid,version_number bigint,doc jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE snap bigint; b record; portfolio boolean; files jsonb;
BEGIN
    IF (doc->'app',doc->'version',jsonb_typeof(doc->'projectId')) IS DISTINCT FROM
        ('"property-management"'::jsonb,'1'::jsonb,'string'::text) OR length(doc->>'projectId')=0 THEN
        RAISE EXCEPTION 'Property Management project and schema required' USING ERRCODE='22023'; END IF;
    files:=coalesce(doc->'files','{}');
    IF jsonb_typeof(files)<>'object' THEN RAISE EXCEPTION 'Invalid file map' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_files.versioned_item VALUES(owner_id,file_id) ON CONFLICT DO NOTHING;
    portfolio:=doc->>'format'='property-management-portfolio';
    INSERT INTO webos_property.native_revision(owner_subject,item,ordinal,native_id,header,has_files)
        VALUES(owner_id,file_id,version_number,doc->>'projectId',CASE WHEN portfolio THEN doc-ARRAY['files','books','activeBookId','projectId'] END,doc?'files')
        RETURNING snapshot INTO snap;
    IF portfolio THEN
        IF jsonb_typeof(doc->'books') IS DISTINCT FROM 'array' OR jsonb_array_length(doc->'books')=0 THEN
            RAISE EXCEPTION 'Expected a portfolio with books' USING ERRCODE='22023'; END IF;
        FOR b IN SELECT v,n FROM jsonb_array_elements(doc->'books') WITH ORDINALITY t(v,n) LOOP
            IF jsonb_typeof(b.v->'id') IS DISTINCT FROM 'string' OR b.v->>'id' !~ '^[A-Za-z0-9_-]{1,64}$' OR
               jsonb_typeof(b.v->'name') IS DISTINCT FROM 'string' OR length(b.v->>'name') NOT BETWEEN 1 AND 80
               OR btrim(b.v->>'name')<>b.v->>'name' THEN RAISE EXCEPTION 'Invalid portfolio book' USING ERRCODE='22023'; END IF;
            PERFORM webos_property.import_book(snap,b.v->>'id',b.n::integer,b.v-ARRAY['id','backup'],b.v->'backup',files);
        END LOOP;
        INSERT INTO webos_property.active_book VALUES(snap,doc->>'activeBookId');
    ELSE
        PERFORM webos_property.import_book(snap,'main',1,NULL,doc,files);
    END IF;
    -- Validates the submitted JSON types, exact monetary values, attachment
    -- reference lengths and the absence of unreferenced file payloads.
    IF webos_property.export_snapshot(snap) IS DISTINCT FROM doc THEN
        RAISE EXCEPTION 'Native facts do not reconstruct the submitted project' USING ERRCODE='22023'; END IF;
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Property Management project: %',SQLERRM USING ERRCODE='22023';
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.import_revision(owner_id text,file_id uuid,version_number bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text:=convert_from(webos_files.revision_bytes(owner_id,file_id,version_number),'UTF8');
BEGIN
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE EXCEPTION 'Invalid project JSON' USING ERRCODE='22023'; END IF;
    PERFORM webos_property.load_snapshot(owner_id,file_id,version_number,raw::jsonb);
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Property Management project: %',SQLERRM USING ERRCODE='22023';
END;
$$;

CREATE FUNCTION webos_property.require_native_access(owner_id text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    PERFORM FROM webos_property.native_access WHERE subject=owner_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Native project unavailable' USING ERRCODE='42501'; END IF;
END;
$$;

CREATE FUNCTION webos_property.write_native(owner_id text,file_id uuid,version_number bigint,doc jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog SET jit=off AS $$
BEGIN
    PERFORM webos_property.require_native_access(owner_id);
    PERFORM webos_property.load_snapshot(owner_id,file_id,version_number,doc);
END;
$$;

CREATE FUNCTION webos_property.read_native(owner_id text,file_id uuid,version_number bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog SET jit=off AS $$
    SELECT webos_property.export_snapshot(n.snapshot) FROM webos_property.native_revision n
    WHERE (n.owner_subject,n.item,n.ordinal)=(owner_id,file_id,version_number)
$$;

CREATE OR REPLACE FUNCTION webos_property.capture_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE tracked boolean;
BEGIN
    IF NEW.codec='property-management/1-json-1' THEN RETURN NEW; END IF;
    SELECT EXISTS(SELECT FROM webos_property.native_revision WHERE owner_subject=NEW.subject AND item=NEW.id) INTO tracked;
    IF NOT tracked AND NOT EXISTS (SELECT FROM webos_files.location WHERE subject=NEW.subject AND id=NEW.id
        AND lower(name) LIKE '%.propertymgmt') THEN RETURN NEW; END IF;
    IF NEW.codec IS NOT NULL THEN RAISE EXCEPTION 'File belongs to another app' USING ERRCODE='22023'; END IF;
    PERFORM FROM webos_property.native_access WHERE subject=NEW.subject FOR SHARE;
    IF FOUND THEN PERFORM webos_property.import_revision(NEW.subject,NEW.id,NEW.ordinal);
    ELSIF tracked THEN RAISE EXCEPTION 'Native project write unavailable' USING ERRCODE='42501'; END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.project_document(entry webos_files.current_entry) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text; snap bigint;
BEGIN
    IF entry.directory OR lower(entry.name) NOT LIKE '%.propertymgmt' OR entry.size>33554432 THEN
        RAISE EXCEPTION 'Expected a Property Management project of at most 32 MiB' USING ERRCODE='22023';
    END IF;
    SELECT snapshot INTO snap FROM webos_property.native_revision n
        WHERE (n.owner_subject,n.item,n.ordinal)=(entry.subject,entry.id,entry.ordinal);
    IF FOUND THEN RETURN webos_property.export_snapshot(snap); END IF;
    raw:=convert_from(webos_files.revision_bytes(entry.subject,entry.id,entry.ordinal),'UTF8');
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN
        RAISE EXCEPTION 'Invalid property project' USING ERRCODE='22023';
    END IF;
    RETURN raw::jsonb;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.complete_work(team uuid,target uuid,book_id text,job text,expected text,completion_date date)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE entry webos_files.current_entry; doc jsonb; position text[]; task jsonb; payload bytea;
    new_digest text; new_ordinal bigint; who text; accepted timestamptz; spec webos_files.project_codec; length bigint;
BEGIN
    IF completion_date IS NULL OR completion_date NOT BETWEEN date '1000-01-01' AND date '9999-12-31' THEN
        RAISE EXCEPTION 'A completion date is required' USING ERRCODE='22023';
    END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    who:=webos_teams.actor('replace');
    entry:=webos_property.assigned_file(team,target,book_id,job,'read');
    IF NOT webos_files.preview_available('property-management') THEN
        RAISE EXCEPTION 'Property Management preview unavailable' USING ERRCODE='42501'; END IF;
    PERFORM webos_property.require_native_access(entry.subject);
    PERFORM webos_teams.assigned_project(team,target,'property-management','property-management.complete-work-order','replace');
    IF expected IS DISTINCT FROM entry.id::text||'.'||entry.ordinal::text THEN
        IF expected=entry.id::text||'.'||(entry.ordinal-1)::text AND EXISTS (
            SELECT FROM webos_property.completion c JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
             WHERE (c.owner_subject,c.item,c.ordinal,c.book,c.work_order,c.completed_on,r.actor)=
                   (entry.subject,entry.id,entry.ordinal,book_id,job,completion_date,who)) THEN
            RETURN entry.id::text||'.'||entry.ordinal::text;
        END IF;
        RAISE EXCEPTION 'Project has a newer accepted revision' USING ERRCODE='WF409';
    END IF;
    doc:=webos_property.project_document(entry);
    PERFORM webos_property.check_identity(team,target,doc);
    position:=webos_property.job_path(doc,book_id,job);
    task:=doc#>position;
    IF coalesce(task->>'status','') NOT IN ('new','assigned','in-progress','waiting') THEN
        RAISE EXCEPTION 'Work order is no longer open' USING ERRCODE='WF409';
    END IF;
    accepted:=clock_timestamp();
    task:=task||jsonb_build_object('status','completed','completedOn',to_char(completion_date,'YYYY-MM-DD'),
        'updatedAt',to_char(accepted AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
    new_ordinal:=entry.ordinal+1;
    SELECT * INTO STRICT spec FROM webos_files.project_codec WHERE codec='property-management/1-json-1';
    payload:=webos_files.write_generated(spec,entry.subject,entry.id,new_ordinal,jsonb_set(doc,position,task,false));
    length:=octet_length(payload);
    IF length>33554432 THEN RAISE EXCEPTION 'Project exceeds 32 MiB' USING ERRCODE='22023'; END IF;
    PERFORM webos_files.check_quota(entry.subject,length-entry.size,0);
    new_digest:=encode(sha256(payload),'hex');
    INSERT INTO webos_files.preview_item VALUES(entry.subject,entry.id,'property-management') ON CONFLICT DO NOTHING;
    IF NOT EXISTS(SELECT FROM webos_files.preview_item p WHERE (p.subject,p.id,p.app)=(entry.subject,entry.id,'property-management')) THEN
        RAISE EXCEPTION 'File belongs to another app' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_files.revision(subject,id,ordinal,digest,actor,accepted_at,codec,export_size)
        VALUES(entry.subject,entry.id,new_ordinal,new_digest,who,accepted,spec.codec,length);
    INSERT INTO webos_property.completion VALUES(entry.subject,entry.id,new_ordinal,book_id,job,completion_date);
    RETURN entry.id::text||'.'||new_ordinal::text;
END;
$$;

-- Pre-conversion files kept their uploaded whitespace and key ordering. Only
-- compare semantic equality to older accepted opaque editions of this same
-- owner and Files item. Reopening or restoring must never reissue a posting.
CREATE FUNCTION webos_property.is_restored_revision(owner_id text,file_id uuid,edition bigint,checked_digest text)
RETURNS boolean LANGUAGE plpgsql STABLE SET search_path=pg_catalog SET jit=off AS $$
DECLARE proposed jsonb;
BEGIN
    IF EXISTS(SELECT FROM webos_files.revision r WHERE (r.subject,r.id,r.digest)=(owner_id,file_id,checked_digest)
              AND r.ordinal<edition) THEN RETURN true; END IF;
    proposed:=webos_property.read_native(owner_id,file_id,edition);
    RETURN EXISTS(SELECT FROM webos_property.native_revision n JOIN webos_files.revision r
        ON (r.subject,r.id,r.ordinal)=(n.owner_subject,n.item,n.ordinal)
        WHERE (n.owner_subject,n.item)=(owner_id,file_id) AND n.ordinal<edition AND r.codec IS NULL
          AND webos_property.export_snapshot(n.snapshot)=proposed);
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.enqueue_rent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE ch webos_accounting.route; b webos_property.book; tx record; known webos_accounting.source_decision;
    sign text; mapped jsonb; original webos_accounting.event; queued uuid; bank_id text; undo uuid; authorized boolean;
BEGIN
    FOR ch IN SELECT r.* FROM webos_teams.project p JOIN webos_accounting.route r
       ON (r.business,r.source_project)=(p.business,p.project) WHERE (p.owner_subject,p.item,p.kind)=(NEW.subject,NEW.id,'property-management') LOOP
        authorized:=false;
        SELECT k.* INTO b FROM webos_property.native_revision n JOIN webos_property.book k USING(snapshot)
         WHERE (n.owner_subject,n.item,n.ordinal,k.local_id)=(NEW.subject,NEW.id,NEW.ordinal,ch.source_book)
           AND n.native_id=(SELECT baseline.native_id FROM webos_property.native_revision baseline
                             WHERE (baseline.owner_subject,baseline.item,baseline.ordinal)=(NEW.subject,NEW.id,ch.starting_ordinal));
        IF NOT FOUND THEN RAISE EXCEPTION 'Routed Property book identity changed' USING ERRCODE='WF409'; END IF;
        -- A user can restore a previous whole Files edition. A new edit cannot silently remove booked rent.
        IF EXISTS (SELECT FROM webos_property.native_revision n JOIN webos_property.book previous USING(snapshot)
            CROSS JOIN LATERAL webos_property.financial_events(previous.book,ch.purpose) gone
            JOIN webos_accounting.source_decision known_tx ON (known_tx.route,known_tx.source_key)=(ch.route,gone.source_key)
            WHERE (n.owner_subject,n.item,n.ordinal,previous.local_id)=(NEW.subject,NEW.id,NEW.ordinal-1,ch.source_book)
              AND known_tx.canonical IS NOT NULL AND NOT EXISTS (SELECT FROM webos_property.financial_events(b.book,ch.purpose) present
                  WHERE present.source_key=gone.source_key))
            AND NOT webos_property.is_restored_revision(NEW.subject,NEW.id,NEW.ordinal,NEW.digest)
        THEN RAISE EXCEPTION 'Removed posting requires a linked correction' USING ERRCODE='WF409'; END IF;
        FOR tx IN SELECT * FROM webos_property.financial_events(b.book,ch.purpose) ORDER BY CASE WHEN kind='bill-payment' AND voided THEN 0 WHEN kind='bill' THEN 1 ELSE 2 END,source_key LOOP
            sign:=encode(sha256(convert_to(jsonb_build_array(tx.kind,tx.day,b.currency,tx.party,tx.bank,tx.reference,tx.lines)::text,'UTF8')),'hex');
            SELECT * INTO known FROM webos_accounting.source_decision d WHERE (d.route,d.source_key)=(ch.route,tx.source_key);
            IF FOUND THEN
                IF known.canonical IS NULL THEN CONTINUE; END IF;
                IF known.signature<>sign THEN RAISE EXCEPTION 'Routed posting requires a linked correction' USING ERRCODE='WF409'; END IF;
                IF NOT tx.voided THEN
                    IF EXISTS(SELECT FROM webos_accounting.event WHERE reverses=known.canonical)
                       AND EXISTS(SELECT FROM webos_property.native_revision n JOIN webos_property.book prev USING(snapshot)
                          CROSS JOIN LATERAL webos_property.financial_events(prev.book,ch.purpose) prior
                          WHERE (n.owner_subject,n.item,n.ordinal,prev.local_id)=(NEW.subject,NEW.id,NEW.ordinal-1,ch.source_book)
                            AND prior.source_key=tx.source_key AND prior.voided)
                       AND NOT webos_property.is_restored_revision(NEW.subject,NEW.id,NEW.ordinal,NEW.digest)
                    THEN RAISE EXCEPTION 'Restoring a reversed posting requires a new dated correction' USING ERRCODE='WF409'; END IF;
                    CONTINUE;
                END IF;
                SELECT * INTO STRICT original FROM webos_accounting.event WHERE event=known.canonical;
                IF EXISTS(SELECT FROM webos_accounting.event WHERE reverses=original.event) THEN CONTINUE; END IF;
                IF original.route<>ch.route OR original.source_key<>tx.source_key THEN
                   RAISE EXCEPTION 'Reverse the original business receipt' USING ERRCODE='WF409'; END IF;
                IF tx.voided_at IS NULL OR left(tx.voided_at,10)::date<tx.day THEN
                   RAISE EXCEPTION 'A dated reversal is required' USING ERRCODE='22023'; END IF;
                IF NOT authorized THEN PERFORM webos_teams.manager(ch.business); authorized:=true; END IF;
                SELECT jsonb_agg(jsonb_build_array(l.account,-l.amount,l.memo) ORDER BY l.position) INTO mapped
                  FROM webos_accounting.event_line l WHERE l.event=original.event;
                undo:=webos_accounting.emit(ch,tx.source_key,NEW.ordinal,'reverse',left(tx.voided_at,10)::date,original.currency,
                   'Reversal of '||original.memo,mapped,NULL,NULL,original.event);
                IF tx.kind='bill' THEN
                    INSERT INTO webos_accounting.prerequisite
                      SELECT undo,reversed.event FROM webos_accounting.prerequisite dep JOIN webos_accounting.event reversed
                      ON reversed.reverses=dep.event WHERE dep.required=original.event;
                END IF;
                CONTINUE;
            END IF;
            IF NOT authorized THEN PERFORM webos_teams.manager(ch.business); authorized:=true; END IF;
            IF tx.voided THEN CONTINUE; END IF;
            IF tx.kind='bill-payment' AND EXISTS(SELECT FROM webos_property.bill_allocation a
                JOIN webos_property.posting bill ON (bill.book,bill.id)=(a.book,a.bill)
                WHERE (a.book,a.payment)=(b.book,tx.source_key) AND bill.posting_date>tx.day)
            THEN RAISE EXCEPTION 'Payment date precedes its vendor bill' USING ERRCODE='22023'; END IF;
            SELECT jsonb_agg(jsonb_build_array(m.target_account,(l.v->>1)::bigint,
                      concat_ws(' / ',tx.party,l.v->>2,l.v->>3,CASE WHEN ch.purpose='vendor' THEN l.v->>5 END)) ORDER BY l.n) INTO mapped
              FROM jsonb_array_elements(tx.lines) WITH ORDINALITY l(v,n)
              LEFT JOIN webos_accounting.account_mapping m ON (m.route,m.source_account)=(ch.route,l.v->>0);
            IF EXISTS (SELECT FROM jsonb_array_elements(mapped) l WHERE l->>0 IS NULL) THEN
                RAISE EXCEPTION 'Missing destination account for a posting' USING ERRCODE='22023'; END IF;
            SELECT m.target_account INTO bank_id FROM webos_accounting.account_mapping m WHERE (m.route,m.source_account)=(ch.route,tx.bank);
            queued:=webos_accounting.emit(ch,tx.source_key,NEW.ordinal,tx.kind,tx.day,coalesce(b.currency,'USD'),
                 concat_ws(' ',CASE tx.kind WHEN 'charge' THEN 'Lease charge' WHEN 'payment' THEN 'Lease receipt' WHEN 'bill' THEN 'Vendor bill' ELSE 'Vendor payment' END,tx.party,tx.reference),
                 mapped,CASE WHEN tx.kind IN ('payment','bill-payment') THEN bank_id END,tx.reference);
            IF tx.kind='bill-payment' THEN
                SELECT * INTO STRICT original FROM webos_accounting.event WHERE event=queued;
                IF (original.route,original.source_key)=(ch.route,tx.source_key) THEN
                    INSERT INTO webos_accounting.prerequisite
                      SELECT queued,d.canonical FROM webos_property.bill_allocation a JOIN webos_accounting.source_decision d
                      ON (d.route,d.source_key)=(ch.route,a.bill) WHERE (a.book,a.payment)=(b.book,tx.source_key)
                        AND d.canonical IS NOT NULL;
                ELSIF original.kind<>'bill-payment' OR
                   (SELECT jsonb_agg(line ORDER BY line) FROM jsonb_array_elements(mapped) line) IS DISTINCT FROM
                   (SELECT jsonb_agg(v ORDER BY v) FROM (SELECT jsonb_build_array(l.account,l.amount,l.memo) v
                      FROM webos_accounting.event_line l WHERE l.event=queued) lines) THEN
                    RAISE EXCEPTION 'Vendor or bill allocation differs for this bank reference' USING ERRCODE='WF409';
                END IF;
            END IF;
            INSERT INTO webos_accounting.source_decision VALUES(ch.route,tx.source_key,sign,queued);
        END LOOP;
    END LOOP;
    RETURN NEW;
END;
$$;

INSERT INTO webos_files.project_codec(codec,app,function_schema,writer,reader,read_guard)
    VALUES('property-management/1-json-1','property-management','webos_property','write_native','read_native','require_native_access');
INSERT INTO webos_files.project_extension VALUES('.propertymgmt','property-management/1-json-1');
REVOKE ALL ON FUNCTION webos_property.load_snapshot(text,uuid,bigint,jsonb),webos_property.require_native_access(text),
    webos_property.write_native(text,uuid,bigint,jsonb),webos_property.read_native(text,uuid,bigint),
    webos_property.is_restored_revision(text,uuid,bigint,text) FROM PUBLIC;
COMMIT;
