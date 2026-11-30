BEGIN;
SELECT pg_advisory_xact_lock(4831,0);

ALTER TABLE webos_property.lease RENAME TO lease_terms;
CREATE TABLE webos_property.lease_space (
    book bigint, lease webos_property.local_key, unit webos_property.local_key,
    position integer NOT NULL CHECK (position > 0),
    PRIMARY KEY (book,lease,unit), UNIQUE (book,lease,position),
    FOREIGN KEY (book,lease) REFERENCES webos_property.lease_terms,
    FOREIGN KEY (book,unit) REFERENCES webos_property.unit
);
CREATE INDEX lease_space_unit ON webos_property.lease_space (book,unit);
CREATE TABLE webos_property.lease_guarantee (
    book bigint, lease webos_property.local_key, party webos_property.local_key, unit webos_property.local_key,
    position integer NOT NULL CHECK (position > 0),
    collection text GENERATED ALWAYS AS ('tenants') STORED,
    PRIMARY KEY (book,lease,party,unit), UNIQUE (book,lease,position),
    FOREIGN KEY (book,collection,party) REFERENCES webos_property.record,
    FOREIGN KEY (book,lease,unit) REFERENCES webos_property.lease_space
);
ALTER TABLE webos_property.lease_space ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.lease_guarantee ENABLE ROW LEVEL SECURITY;
INSERT INTO webos_property.lease_space SELECT book,id,unit,1 FROM webos_property.lease_terms;

-- Existing read clients see the posting unit at position one. A guarantee may
-- name a contact who is not an occupant. Each guarantee covers one named space.
CREATE VIEW webos_property.lease AS
SELECT l.book,l.id,s.unit,l.starts,l.ends,l.deposit,l.lease_type,l.draft,l.collection
FROM webos_property.lease_terms l
JOIN webos_property.lease_space s ON (s.book,s.lease,s.position)=(l.book,l.id,1);

CREATE FUNCTION webos_property.import_lease_scope(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS (SELECT FROM webos_property.record r WHERE r.book=b AND r.collection='leases' AND (
        (r.remainder?'additionalUnitIds' AND jsonb_typeof(r.remainder->'additionalUnitIds')<>'array') OR
        (r.remainder?'guarantees' AND jsonb_typeof(r.remainder->'guarantees')<>'array'))) THEN
        RAISE EXCEPTION 'Expected ordered lease spaces and guarantees' USING ERRCODE='22023';
    END IF;
    INSERT INTO webos_property.lease_space
    SELECT b,r.id,s.value#>>'{}',s.n+1 FROM webos_property.record r
    CROSS JOIN LATERAL jsonb_array_elements(r.remainder->'additionalUnitIds') WITH ORDINALITY s(value,n)
    WHERE r.book=b AND r.collection='leases';
    INSERT INTO webos_property.lease_guarantee(book,lease,party,unit,position)
    SELECT b,r.id,g.value->>'partyId',g.value->>'unitId',g.n FROM webos_property.record r
    CROSS JOIN LATERAL jsonb_array_elements(r.remainder->'guarantees') WITH ORDINALITY g(value,n)
    WHERE r.book=b AND r.collection='leases';
    UPDATE webos_property.record r SET remainder=webos_property.mask(remainder,ARRAY['additionalUnitIds','guarantees'])
    WHERE r.book=b AND r.collection='leases' AND r.remainder ?| ARRAY['additionalUnitIds','guarantees'];

    -- Existing single-unit agreements may have historical overlaps. For an
    -- additional space require disjoint occupancy with every other agreement.
    IF EXISTS (SELECT FROM webos_property.lease_space a
      JOIN webos_property.lease_space z ON (z.book,z.unit)=(a.book,a.unit) AND z.lease<>a.lease
      JOIN webos_property.lease_terms l ON (l.book,l.id)=(a.book,a.lease)
      JOIN webos_property.lease_terms m ON (m.book,m.id)=(z.book,z.lease)
      JOIN webos_property.record lr ON (lr.book,lr.collection,lr.id)=(a.book,'leases',a.lease)
      JOIN webos_property.record mr ON (mr.book,mr.collection,mr.id)=(z.book,'leases',z.lease)
      WHERE a.book=b AND a.position>1 AND NOT coalesce(l.draft,false) AND NOT coalesce(m.draft,false)
        AND coalesce(webos_property.iso_day(lr.remainder#>'{moveOut,date}'),
            CASE WHEN l.lease_type='fixed' THEN l.ends END,'infinity')>=coalesce(m.starts,'-infinity')
        AND coalesce(webos_property.iso_day(mr.remainder#>'{moveOut,date}'),
            CASE WHEN m.lease_type='fixed' THEN m.ends END,'infinity')>=coalesce(l.starts,'-infinity')) THEN
        RAISE EXCEPTION 'Covered unit already has a lease for those dates' USING ERRCODE='22023';
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.import_lease_scope(bigint) FROM PUBLIC;

CREATE OR REPLACE VIEW webos_property.record_export AS SELECT r.book,r.collection,r.position,
    webos_property.restore_fields(r.remainder,
        CASE WHEN r.collection='properties' THEN jsonb_build_object('name',site.name,'timeZone',site.zone,'owners',
            coalesce((SELECT jsonb_agg(o.metadata||jsonb_build_object('ownerId',o.owner,'pct',o.percent) ORDER BY o.position)
                FROM webos_property.ownership o WHERE (o.book,o.property)=(r.book,r.id)),'[]'))
        WHEN r.collection IN ('tenants','owners','vendors','applicants') THEN jsonb_build_object(
            'emails',coalesce((SELECT jsonb_agg(c.value ORDER BY c.position) FROM webos_property.contact c WHERE
                (c.book,c.collection,c.id,c.channel)=(r.book,r.collection,r.id,'emails')),'[]'),
            'phones',coalesce((SELECT jsonb_agg(c.value ORDER BY c.position) FROM webos_property.contact c WHERE
                (c.book,c.collection,c.id,c.channel)=(r.book,r.collection,r.id,'phones')),'[]'))
        WHEN r.collection='units' THEN jsonb_build_object('propertyId',u.property)
        WHEN r.collection='leases' THEN jsonb_build_object('propertyId',lu.property,'unitId',l.unit,'start',to_char(l.starts,'YYYY-MM-DD'),
            'end',to_char(l.ends,'YYYY-MM-DD'),'type',l.lease_type,'deposit',l.deposit,'draft',l.draft,
            'additionalUnitIds',coalesce((SELECT jsonb_agg(s.unit ORDER BY s.position)
                FROM webos_property.lease_space s WHERE (s.book,s.lease)=(r.book,r.id) AND s.position>1),'[]'),
            'guarantees',coalesce((SELECT jsonb_agg(jsonb_build_object('partyId',g.party,'unitId',g.unit) ORDER BY g.position)
                FROM webos_property.lease_guarantee g WHERE (g.book,g.lease)=(r.book,r.id)),'[]'),
            'tenantIds',coalesce((SELECT jsonb_agg(t.tenant ORDER BY t.position) FROM webos_property.lease_tenant t
                WHERE (t.book,t.lease)=(r.book,r.id)),'[]'),
            'recurring',coalesce((SELECT jsonb_agg(c.value ORDER BY c.position) FROM webos_property.charge_export c
                WHERE (c.book,c.lease)=(r.book,r.id)),'[]'))
        WHEN p.id IS NOT NULL THEN jsonb_build_object('date',to_char(p.posting_date,'YYYY-MM-DD'),'kind',p.kind,
            'lines',(SELECT jsonb_agg(line.remainder||jsonb_build_object('accountId',line.account,'amount',line.amount)
                ORDER BY line.position) FROM webos_property.posting_line line WHERE (line.book,line.posting)=(p.book,p.id)))
        ELSE '{}'::jsonb END ||
        CASE WHEN r.remainder?'attachments' THEN jsonb_build_object('attachments',coalesce((
            SELECT jsonb_agg(ar.metadata||jsonb_build_object('path',ar.path,'size',octet_length(body.bytes)) ORDER BY ar.position)
              FROM webos_property.attachment_ref ar JOIN webos_property.attachment a USING(book,path)
              JOIN webos_files.content body ON body.digest=a.digest
             WHERE (ar.book,ar.collection,ar.record_id)=(r.book,r.collection,r.id)),'[]'))
        ELSE '{}'::jsonb END)||jsonb_build_object('id',r.id) AS value
    FROM webos_property.record r
    LEFT JOIN webos_property.property site ON r.collection='properties' AND (site.book,site.id)=(r.book,r.id)
    LEFT JOIN webos_property.posting p ON (p.book,p.collection,p.id)=(r.book,r.collection,r.id)
    LEFT JOIN webos_property.unit u ON r.collection='units' AND (u.book,u.id)=(r.book,r.id)
    LEFT JOIN webos_property.lease l ON r.collection='leases' AND (l.book,l.id)=(r.book,r.id)
    LEFT JOIN webos_property.unit lu ON (lu.book,lu.id)=(l.book,l.unit);


ALTER TABLE webos_property.lease_terms DROP COLUMN unit;
ALTER TABLE webos_property.lease_terms ADD COLUMN primary_position integer GENERATED ALWAYS AS (1) STORED,
    ADD CONSTRAINT lease_requires_primary FOREIGN KEY (book,id,primary_position)
    REFERENCES webos_property.lease_space(book,lease,position) DEFERRABLE INITIALLY DEFERRED;

-- Old revisions remain byte-identical, including files with absent or empty
-- optional fields. Abort the migration if an existing populated scope is invalid.
DO $$
DECLARE b bigint; snap bigint; original jsonb;
BEGIN
  FOR b IN SELECT DISTINCT book FROM webos_property.record
      WHERE collection='leases' AND remainder ?| ARRAY['additionalUnitIds','guarantees'] LOOP
    SELECT snapshot INTO snap FROM webos_property.book WHERE book=b;
    SELECT convert_from(c.bytes,'UTF8')::jsonb INTO STRICT original FROM webos_property.native_revision n
      JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(n.owner_subject,n.item,n.ordinal)
      JOIN webos_files.content c USING(digest) WHERE n.snapshot=snap;
    PERFORM webos_property.import_lease_scope(b);
    IF EXISTS (SELECT FROM webos_property.book k WHERE k.snapshot=snap AND k.book=b
       AND webos_property.export_book(k) IS DISTINCT FROM
       (CASE WHEN original->>'format'='property-management-portfolio' THEN
          (SELECT entry->'backup' FROM jsonb_array_elements(original->'books') entry WHERE entry->>'id'=k.local_id)
        ELSE original-ARRAY['files','projectId'] END)) THEN
      RAISE EXCEPTION 'Historical lease scope did not reconstruct' USING ERRCODE='22023';
    END IF;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.import_book(snap bigint, local_book text, pos integer, wrapper jsonb, doc jsonb, files jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE b bigint; collections jsonb:=doc->'collections'; item record; raw bytea; hash text;
    lease_fields text[]:=ARRAY['unitId','propertyId','tenantIds','recurring','start','end','deposit','type','draft','attachments'];
    charge_fields text[]:=ARRAY['accountId','amount','day','start','end','postedThrough','memo'];
BEGIN
    IF (doc->'format',doc->'version',jsonb_typeof(collections)) IS DISTINCT FROM
       ('"property-management-backup"'::jsonb,'1'::jsonb,'object'::text) OR
       EXISTS (SELECT FROM jsonb_each(collections) c WHERE jsonb_typeof(c.value)<>'array' OR NOT (
           c.key=ANY(ARRAY['properties','units','leases','tenants','owners','vendors','applicants','workOrders','tasks',
               'accounts','reconciliations','budgets','inspections','messages','events','team','transactions'])
           OR c.key ~ '^tx\.[1-9][0-9]{3}-(0[1-9]|1[0-2])$')) THEN
        RAISE EXCEPTION 'Invalid native book collections' USING ERRCODE='22023';
    END IF;
    IF EXISTS(SELECT FROM webos_property.input_rows(collections) WHERE
        jsonb_typeof(data->'id') IS DISTINCT FROM 'string' OR
        (data?'attachments' AND jsonb_typeof(data->'attachments')<>'array') OR
        (collection='leases' AND ((data?'tenantIds' AND jsonb_typeof(data->'tenantIds')<>'array')
                               OR (data?'recurring' AND jsonb_typeof(data->'recurring')<>'array')))) THEN
        RAISE EXCEPTION 'Invalid native record' USING ERRCODE='22023'; END IF;
    IF EXISTS(SELECT FROM (SELECT DISTINCT p->>'timeZone' AS zone FROM jsonb_array_elements(collections->'properties') p
           WHERE p->>'timeZone' IS NOT NULL) z WHERE (zone<>'UTC' AND strpos(zone,'/')=0) OR NOT EXISTS
           (SELECT FROM pg_timezone_names WHERE name=z.zone)) THEN
        RAISE EXCEPTION 'Invalid property time zone' USING ERRCODE='22023'; END IF;
    IF wrapper IS NOT NULL AND doc#>>'{settings,currency}' IS NULL THEN
        RAISE EXCEPTION 'Missing portfolio book currency' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_property.book(snapshot,local_id,position,wrapper,header,currency)
    VALUES(snap,local_book,pos,wrapper,((CASE WHEN wrapper IS NULL THEN doc-'projectId' ELSE doc END)-ARRAY['collections','files'])#-'{settings,currency}',doc#>>'{settings,currency}')
        RETURNING book INTO b;
    INSERT INTO webos_property.collection SELECT b,k FROM jsonb_object_keys(collections) k;
    INSERT INTO webos_property.record
        SELECT b,collection,data->>'id',seq,webos_property.mask(data-'id',
            CASE WHEN collection='properties' THEN ARRAY['name','timeZone','owners','attachments']
            WHEN collection IN ('owners','tenants','vendors','applicants') THEN ARRAY['emails','phones','attachments']
            WHEN collection='leases' THEN lease_fields WHEN collection='units' THEN ARRAY['propertyId','attachments']
            WHEN collection='transactions' OR starts_with(collection,'tx.') THEN ARRAY['lines','date','kind','attachments']
            ELSE ARRAY['attachments'] END)
        FROM webos_property.input_rows(collections);
    INSERT INTO webos_property.property(book,id,name,zone)
        SELECT b,r->>'id',r->>'name',r->>'timeZone' FROM jsonb_array_elements(collections->'properties') r;
    INSERT INTO webos_property.ownership(book,property,owner,position,percent,metadata)
        SELECT b,r->>'id',o.v->>'ownerId',o.n,(o.v->>'pct')::numeric,o.v-ARRAY['ownerId','pct']
        FROM jsonb_array_elements(collections->'properties') r, jsonb_array_elements(r->'owners') WITH ORDINALITY o(v,n);
    IF EXISTS(SELECT FROM webos_property.ownership o WHERE o.book=b GROUP BY o.property HAVING sum(o.percent)<>100)
        THEN RAISE EXCEPTION 'Ownership shares do not total one hundred' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_property.contact
        SELECT b,r.collection,r.data->>'id',k.channel,c.n,c.v#>>'{}' FROM webos_property.input_rows(collections) r,
            (VALUES ('emails'),('phones')) k(channel), jsonb_array_elements(CASE WHEN r.collection IN
                ('owners','tenants','vendors','applicants') THEN r.data->k.channel END) WITH ORDINALITY c(v,n);
    INSERT INTO webos_property.unit(book,id,property)
        SELECT b,r->>'id',r->>'propertyId' FROM jsonb_array_elements(collections->'units') r;
    INSERT INTO webos_property.lease_terms(book,id,starts,ends,deposit,lease_type,draft)
        SELECT b,r->>'id',webos_property.iso_day(r->'start'),webos_property.iso_day(r->'end'),
               (r->>'deposit')::numeric,r->>'type',(r->>'draft')::boolean
          FROM jsonb_array_elements(collections->'leases') r;
    INSERT INTO webos_property.lease_space
        SELECT b,r->>'id',r->>'unitId',1 FROM jsonb_array_elements(collections->'leases') r;
    PERFORM webos_property.import_lease_scope(b);
    IF EXISTS(SELECT FROM jsonb_array_elements(collections->'leases') r JOIN webos_property.unit u
         ON u.book=b AND u.id=r->>'unitId' WHERE u.property IS DISTINCT FROM r->>'propertyId') THEN
        RAISE EXCEPTION 'Lease property differs from its unit' USING ERRCODE='22023';
    END IF;
    INSERT INTO webos_property.lease_tenant(book,lease,tenant,position)
        SELECT b,r->>'id',t.value#>>'{}',t.n FROM jsonb_array_elements(collections->'leases') r,
            jsonb_array_elements(r->'tenantIds') WITH ORDINALITY t(value,n);
    INSERT INTO webos_property.recurring_charge(book,lease,id,position,account,amount,due_day,starts,ends,posted_through,memo,remainder)
        SELECT b,r->>'id',t.v->>'id',t.n,t.v->>'accountId',(t.v->>'amount')::numeric,(t.v->>'day')::integer,
            webos_property.iso_day(t.v->'start'),webos_property.iso_day(t.v->'end'),webos_property.iso_day(t.v->'postedThrough'),
            t.v->>'memo',webos_property.mask(t.v-'id',charge_fields)
            FROM jsonb_array_elements(collections->'leases') r, jsonb_array_elements(r->'recurring') WITH ORDINALITY t(v,n);
    INSERT INTO webos_property.posting(book,id,collection,posting_date,kind)
        SELECT b,data->>'id',collection,webos_property.iso_day(data->'date'),data->>'kind'
          FROM webos_property.input_rows(collections) WHERE collection='transactions' OR starts_with(collection,'tx.');
    INSERT INTO webos_property.posting_line(book,posting,position,account,amount,remainder)
        SELECT b,r.data->>'id',line.n,line.v->>'accountId',(line.v->>'amount')::numeric,line.v-ARRAY['accountId','amount']
          FROM webos_property.input_rows(collections) r,
            LATERAL jsonb_array_elements(CASE WHEN r.collection='transactions' OR starts_with(r.collection,'tx.')
                THEN r.data->'lines' END) WITH ORDINALITY line(v,n);
    IF EXISTS(SELECT FROM webos_property.posting p WHERE p.book=b AND
        ((p.collection<>'transactions' AND p.collection<>'tx.'||to_char(p.posting_date,'YYYY-MM')) OR
         NOT EXISTS(SELECT FROM webos_property.posting_line l WHERE (l.book,l.posting)=(p.book,p.id)
            GROUP BY l.book,l.posting HAVING count(*)>=2 AND sum(l.amount)=0))) THEN
        RAISE EXCEPTION 'Unbalanced posting or incorrect month' USING ERRCODE='22023'; END IF;
    PERFORM webos_property.iso_day(r.data->'dueDate') FROM webos_property.input_rows(collections) r
      WHERE (r.collection='transactions' OR starts_with(r.collection,'tx.')) AND coalesce(r.data->>'dueDate','')<>'';
    FOR item IN SELECT DISTINCT a->>'path' AS path FROM webos_property.input_rows(collections) r,
        jsonb_array_elements(r.data->'attachments') a LOOP
        IF item.path IS NULL OR jsonb_typeof(files->item.path) IS DISTINCT FROM 'string' OR EXISTS(
            SELECT FROM webos_property.attachment a JOIN webos_property.book k USING(book) WHERE k.snapshot=snap AND a.path=item.path)
        THEN RAISE EXCEPTION 'Missing or cross-book attachment' USING ERRCODE='22023'; END IF;
        raw:=decode(files->>item.path,'base64');
        IF replace(encode(raw,'base64'),chr(10),'')<>files->>item.path THEN
            RAISE EXCEPTION 'Invalid base64 attachment' USING ERRCODE='22023'; END IF;
        hash:=encode(sha256(raw),'hex');
        INSERT INTO webos_files.content(bytes) VALUES(raw) ON CONFLICT(digest) DO NOTHING;
        INSERT INTO webos_property.attachment VALUES(b,item.path,hash);
    END LOOP;
    INSERT INTO webos_property.attachment_ref
        SELECT b,r.collection,r.data->>'id',a.n,a.v->>'path',a.v-ARRAY['path','size']
        FROM webos_property.input_rows(collections) r, jsonb_array_elements(r.data->'attachments') WITH ORDINALITY a(v,n);
END;
$$;


COMMIT;
