BEGIN;
CREATE SCHEMA webos_property;
INSERT INTO webos_teams.command VALUES ('property-management','property-management.complete-work-order');
CREATE TABLE webos_property.project_identity (
    business uuid, project uuid, native_id uuid NOT NULL, PRIMARY KEY (business,project),
    FOREIGN KEY (business,project) REFERENCES webos_teams.project ON DELETE CASCADE
);
CREATE TABLE webos_property.assignment (
    business uuid, project uuid, book text, work_order text, worker text,
    PRIMARY KEY (business,project,book,work_order,worker),
    FOREIGN KEY (business,project) REFERENCES webos_property.project_identity ON DELETE CASCADE,
    FOREIGN KEY (business,worker) REFERENCES webos_teams.member ON DELETE CASCADE,
    CHECK (book ~ '^[A-Za-z0-9_-]{1,64}$' AND work_order ~ '^[A-Za-z0-9_-]{1,64}$')
);
-- The Files revision supplies the accepting actor, digest and timestamp.
CREATE TABLE webos_property.completion (
    owner_subject text, item uuid, ordinal bigint, book text NOT NULL, work_order text NOT NULL,
    completed_on date NOT NULL, PRIMARY KEY(owner_subject,item,ordinal),
    FOREIGN KEY (owner_subject,item,ordinal) REFERENCES webos_files.revision
);
ALTER TABLE webos_property.project_identity ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.assignment ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.completion ENABLE ROW LEVEL SECURITY;

-- Return the position in the native file. Enforce unambiguous book and job identities
-- on each use because the owner can replace the entire project through Files.
CREATE FUNCTION webos_property.job_path(doc jsonb, book_id text, job text) RETURNS text[]
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE base text[]; books bigint[]; positions bigint[];
BEGIN
    IF (doc->'app',doc->'version') IS DISTINCT FROM ('"property-management"'::jsonb,'1'::jsonb)
        OR jsonb_typeof(doc)<>'object' OR book_id IS NULL OR job IS NULL
        OR book_id !~ '^[A-Za-z0-9_-]{1,64}$' OR job !~ '^[A-Za-z0-9_-]{1,64}$' THEN
        RAISE EXCEPTION 'Property Management project and work order required' USING ERRCODE='22023';
    END IF;
    IF doc->>'format'='property-management-backup' AND book_id='main' THEN
        base:=ARRAY['collections','workOrders'];
    ELSIF doc->>'format'='property-management-portfolio' AND jsonb_typeof(doc->'books')='array' THEN
        SELECT array_agg(n-1) INTO books FROM jsonb_array_elements(doc->'books') WITH ORDINALITY AS b(value,n)
            WHERE value->>'id'=book_id;
        IF cardinality(books)=1 THEN
            base:=ARRAY['books',books[1]::text,'backup'];
            IF (doc#>(base||ARRAY['format']),doc#>(base||ARRAY['version'])) IS DISTINCT FROM
                ('"property-management-backup"'::jsonb,'1'::jsonb) THEN
                RAISE EXCEPTION 'Invalid portfolio book' USING ERRCODE='22023';
            END IF;
            base:=base||ARRAY['collections','workOrders'];
        END IF;
    END IF;
    IF base IS NULL OR jsonb_typeof(doc#>base) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Work order unavailable' USING ERRCODE='WF409';
    END IF;
    SELECT array_agg(n-1) INTO positions FROM jsonb_array_elements(doc#>base) WITH ORDINALITY AS w(value,n)
        WHERE value->'id'=to_jsonb(job);
    IF cardinality(positions) IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Work order unavailable or ambiguous' USING ERRCODE='WF409';
    END IF;
    RETURN base||ARRAY[positions[1]::text];
END;
$$;

CREATE FUNCTION webos_property.project_document(entry webos_files.current_entry) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text;
BEGIN
    IF entry.directory OR lower(entry.name) NOT LIKE '%.propertymgmt' OR entry.size>33554432 THEN
        RAISE EXCEPTION 'Expected a Property Management project of at most 32 MiB' USING ERRCODE='22023';
    END IF;
    SELECT convert_from(bytes,'UTF8') INTO STRICT raw FROM webos_files.content WHERE digest=entry.digest;
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN
        RAISE EXCEPTION 'Invalid property project' USING ERRCODE='22023';
    END IF;
    RETURN raw::jsonb;
END;
$$;

CREATE FUNCTION webos_property.assign_work(team uuid, names text[], expected text, book_id text, job text, worker_id text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE owner_id text := webos_teams.manager(team); entry webos_files.current_entry; target uuid; doc jsonb; expected_native uuid;
BEGIN
    PERFORM pg_advisory_xact_lock(4831,0);
    target:=webos_teams.bind_project(team,names,expected,'property-management');
    SELECT e.* INTO STRICT entry FROM webos_files.find_entry(owner_id,names) e;
    doc:=webos_property.project_document(entry);
    PERFORM webos_property.job_path(doc,book_id,job);
    expected_native:=(doc->>'projectId')::uuid;
    INSERT INTO webos_property.project_identity VALUES(team,target,expected_native) ON CONFLICT DO NOTHING;
    IF NOT EXISTS(SELECT FROM webos_property.project_identity i WHERE (i.business,i.project,i.native_id)=(team,target,expected_native)) THEN
        RAISE EXCEPTION 'Saved project identity changed' USING ERRCODE='WF409';
    END IF;
    PERFORM webos_teams.set_grant(team,target,worker_id,'property-management.complete-work-order',true);
    INSERT INTO webos_property.assignment VALUES(team,target,book_id,job,worker_id) ON CONFLICT DO NOTHING;
    RETURN target;
END;
$$;

-- Only the worker's current assignments are listed. Personal owner paths,
-- tenant details, attachments and financial records are absent from this projection.
CREATE FUNCTION webos_property.list_assignments() RETURNS TABLE(business uuid, business_name text, project uuid,
    file_name text, book text, work_order text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.actor('read');
BEGIN
    RETURN QUERY SELECT b.id,b.name,p.project,l.name,j.book,j.work_order FROM webos_property.assignment j
      JOIN webos_teams.project p USING(business,project) JOIN webos_teams.business b ON b.id=p.business
      JOIN webos_files.location l ON (l.subject,l.id)=(p.owner_subject,p.item)
      JOIN webos_teams.project_grant g ON (g.business,g.project,g.subject)=(j.business,j.project,j.worker)
      JOIN webos_identity.account a ON a.subject=p.owner_subject JOIN webos_teams.enrolled e ON e.subject=a.subject
      JOIN webos_teams.member m ON (m.business,m.subject)=(p.business,p.owner_subject)
      JOIN webos_files.home h ON h.subject=p.owner_subject JOIN webos_files.home_permission hp ON hp.subject=h.subject
      WHERE j.worker=who AND g.command='property-management.complete-work-order' AND NOT a.disabled AND m.role='manager'
        AND h.enabled AND h.state='ready' AND hp.operation='read' AND hp.allowed AND lower(l.name) LIKE '%.propertymgmt'
      ORDER BY b.id,p.project,j.book,j.work_order;
END;
$$;

CREATE FUNCTION webos_property.assigned_file(team uuid,target uuid,book_id text,job text,operation text)
RETURNS webos_files.current_entry LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE assignment webos_teams.project; entry webos_files.current_entry;
BEGIN
    assignment:=webos_teams.assigned_project(team,target,'property-management','property-management.complete-work-order',operation);
    PERFORM FROM webos_property.assignment j WHERE (j.business,j.project,j.book,j.work_order,j.worker)=
        (team,target,book_id,job,webos_teams.actor(operation)) FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Assigned work order required' USING ERRCODE='42501'; END IF;
    SELECT e.* INTO STRICT entry FROM webos_files.current_entry e
        WHERE (e.subject,e.id)=(assignment.owner_subject,assignment.item);
    RETURN entry;
END;
$$;

CREATE FUNCTION webos_property.check_identity(team uuid,target uuid,doc jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM webos_property.project_identity i
        WHERE (i.business,i.project,i.native_id::text)=(team,target,doc->>'projectId')) THEN
        RAISE EXCEPTION 'Saved project identity changed' USING ERRCODE='WF409';
    END IF;
END;
$$;

CREATE FUNCTION webos_property.open_work(team uuid,target uuid,book_id text,job text)
RETURNS TABLE(revision text,title text,status text,completed_on text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE entry webos_files.current_entry; doc jsonb; row_data jsonb;
BEGIN
    entry:=webos_property.assigned_file(team,target,book_id,job,'read');
    doc:=webos_property.project_document(entry);
    PERFORM webos_property.check_identity(team,target,doc);
    row_data:=doc#>webos_property.job_path(doc,book_id,job);
    RETURN QUERY SELECT entry.id::text||'.'||entry.ordinal::text, row_data->>'title',row_data->>'status',row_data->>'completedOn';
END;
$$;

CREATE FUNCTION webos_property.complete_work(team uuid,target uuid,book_id text,job text,expected text,completion_date date)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE entry webos_files.current_entry; doc jsonb; position text[]; task jsonb; payload bytea;
    new_digest text; new_ordinal bigint; who text; accepted timestamptz;
BEGIN
    IF completion_date IS NULL OR completion_date NOT BETWEEN date '1000-01-01' AND date '9999-12-31' THEN
        RAISE EXCEPTION 'A completion date is required' USING ERRCODE='22023';
    END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    who:=webos_teams.actor('replace');
    entry:=webos_property.assigned_file(team,target,book_id,job,'read');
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
    payload:=convert_to(jsonb_set(doc,position,task,false)::text,'UTF8');
    IF octet_length(payload)>33554432 THEN RAISE EXCEPTION 'Project exceeds 32 MiB' USING ERRCODE='22023'; END IF;
    PERFORM webos_files.check_quota(entry.subject,octet_length(payload)-entry.size,0);
    new_digest:=encode(sha256(payload),'hex');
    new_ordinal:=entry.ordinal+1;
    INSERT INTO webos_files.content(bytes) VALUES(payload) ON CONFLICT (digest) DO NOTHING;
    INSERT INTO webos_files.revision VALUES(entry.subject,entry.id,new_ordinal,new_digest,who,accepted);
    INSERT INTO webos_property.completion VALUES(entry.subject,entry.id,new_ordinal,book_id,job,completion_date);
    RETURN entry.id::text||'.'||new_ordinal::text;
END;
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA webos_property FROM PUBLIC;
COMMIT;
