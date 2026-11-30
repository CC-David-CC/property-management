BEGIN;

-- Native facts are immutable per accepted Files revision. Two copies with the
-- same in-document projectId have independent histories and access decisions.
CREATE TABLE webos_property.native_access (subject text PRIMARY KEY REFERENCES webos_identity.subject);
CREATE TABLE webos_property.native_revision (
    snapshot bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_subject text NOT NULL, item uuid NOT NULL, ordinal bigint NOT NULL,
    native_id text NOT NULL, header jsonb, has_files boolean NOT NULL,
    UNIQUE(owner_subject,item,ordinal),
    FOREIGN KEY(owner_subject,item,ordinal) REFERENCES webos_files.revision
);
CREATE TABLE webos_property.book (
    book bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    snapshot bigint NOT NULL REFERENCES webos_property.native_revision, local_id text NOT NULL,
    position integer NOT NULL CHECK(position>0), wrapper jsonb, header jsonb NOT NULL,
    currency text CHECK(currency=ANY(string_to_array('AED AFN ALL AMD ANG AOA ARS AUD AWG AZN BAM BBD BDT BGN BIF BMD BND BOB BRL BSD BTN BWP BYN BZD CAD CDF CHF CLP CNY COP CRC CUC CUP CVE CZK DJF DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GNF GTQ GYD HKD HNL HRK HTG HUF IDR ILS INR IQD IRR ISK JMD JPY KES KGS KHR KMF KPW KRW KYD KZT LAK LBP LKR LRD LSL MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MYR MZN NAD NGN NIO NOK NPR NZD PAB PEN PGK PHP PKR PLN PYG QAR RON RSD RUB RWF SAR SBD SCR SDG SEK SGD SHP SLE SLL SOS SRD SSP STN SVC SYP SZL THB TJS TMT TOP TRY TTD TWD TZS UAH UGX USD UYU UZS VES VND VUV WST XAF XCD XCG XDR XOF XPF XSU YER ZAR ZMW ZWG ZWL',' '))), UNIQUE(snapshot,local_id), UNIQUE(snapshot,position)
);
CREATE TABLE webos_property.active_book (
    snapshot bigint PRIMARY KEY, local_id text NOT NULL,
    FOREIGN KEY(snapshot,local_id) REFERENCES webos_property.book(snapshot,local_id)
);
CREATE TABLE webos_property.collection (
    book bigint REFERENCES webos_property.book, name text, PRIMARY KEY(book,name)
);
CREATE DOMAIN webos_property.local_key AS text CHECK (VALUE ~ '^[A-Za-z0-9_-]{1,64}$');
CREATE DOMAIN webos_property.minor_units AS numeric CHECK (VALUE=trunc(VALUE) AND abs(VALUE)<=9007199254740991);
CREATE TABLE webos_property.record (
    book bigint, collection text, id webos_property.local_key, position integer NOT NULL CHECK(position>0),
    remainder jsonb NOT NULL, PRIMARY KEY(book,collection,id), UNIQUE(book,collection,position),
    FOREIGN KEY(book,collection) REFERENCES webos_property.collection
);
CREATE TABLE webos_property.property (
    book bigint, id webos_property.local_key, name text, zone text,
    collection text GENERATED ALWAYS AS ('properties') STORED,
    PRIMARY KEY(book,id), FOREIGN KEY(book,collection,id) REFERENCES webos_property.record
);
CREATE TABLE webos_property.ownership (
    book bigint, property webos_property.local_key, owner webos_property.local_key,
    position integer NOT NULL CHECK(position>0), percent numeric NOT NULL CHECK(percent BETWEEN 0 AND 100),
    metadata jsonb NOT NULL, collection text GENERATED ALWAYS AS ('owners') STORED,
    PRIMARY KEY(book,property,owner), UNIQUE(book,property,position),
    FOREIGN KEY(book,property) REFERENCES webos_property.property, FOREIGN KEY(book,collection,owner) REFERENCES webos_property.record
);
CREATE TABLE webos_property.contact (
    book bigint, collection text, id webos_property.local_key, channel text CHECK(channel IN ('emails','phones')),
    position integer CHECK(position>0), value text NOT NULL, PRIMARY KEY(book,collection,id,channel,position),
    FOREIGN KEY(book,collection,id) REFERENCES webos_property.record
);
CREATE TABLE webos_property.unit (
    book bigint, id webos_property.local_key, property webos_property.local_key NOT NULL,
    collection text GENERATED ALWAYS AS ('units') STORED,
    PRIMARY KEY(book,id), FOREIGN KEY(book,collection,id) REFERENCES webos_property.record,
    FOREIGN KEY(book,property) REFERENCES webos_property.property
);
CREATE TABLE webos_property.lease (
    book bigint, id webos_property.local_key, unit webos_property.local_key NOT NULL,
    starts date, ends date, deposit webos_property.minor_units, lease_type text, draft boolean,
    collection text GENERATED ALWAYS AS ('leases') STORED,
    PRIMARY KEY(book,id), FOREIGN KEY(book,collection,id) REFERENCES webos_property.record,
    FOREIGN KEY(book,unit) REFERENCES webos_property.unit
);
CREATE TABLE webos_property.lease_tenant (
    book bigint, lease webos_property.local_key, tenant webos_property.local_key,
    position integer NOT NULL CHECK(position>0), collection text GENERATED ALWAYS AS ('tenants') STORED,
    PRIMARY KEY(book,lease,tenant), UNIQUE(book,lease,position),
    FOREIGN KEY(book,lease) REFERENCES webos_property.lease,
    FOREIGN KEY(book,collection,tenant) REFERENCES webos_property.record
);
CREATE TABLE webos_property.recurring_charge (
    book bigint, lease webos_property.local_key, id webos_property.local_key,
    position integer NOT NULL CHECK(position>0), account webos_property.local_key NOT NULL,
    amount webos_property.minor_units NOT NULL, due_day integer NOT NULL CHECK(due_day BETWEEN 1 AND 31),
    starts date NOT NULL, ends date, posted_through date, memo text, remainder jsonb NOT NULL,
    collection text GENERATED ALWAYS AS ('accounts') STORED,
    PRIMARY KEY(book,lease,id), UNIQUE(book,lease,position),
    FOREIGN KEY(book,lease) REFERENCES webos_property.lease,
    FOREIGN KEY(book,collection,account) REFERENCES webos_property.record
);
CREATE TABLE webos_property.posting (
    book bigint, id webos_property.local_key, collection text NOT NULL,
    posting_date date NOT NULL, kind text, PRIMARY KEY(book,id),
    FOREIGN KEY(book,collection,id) REFERENCES webos_property.record
);
CREATE TABLE webos_property.posting_line (
    book bigint, posting webos_property.local_key, position integer CHECK(position>0),
    account webos_property.local_key NOT NULL, amount webos_property.minor_units NOT NULL,
    remainder jsonb NOT NULL, collection text GENERATED ALWAYS AS ('accounts') STORED,
    PRIMARY KEY(book,posting,position), FOREIGN KEY(book,posting) REFERENCES webos_property.posting,
    FOREIGN KEY(book,collection,account) REFERENCES webos_property.record
);
-- Paths live within one book, and are unique across a portfolio's wire file map.
CREATE TABLE webos_property.attachment (
    book bigint REFERENCES webos_property.book, path text CHECK(length(path)>0),
    digest text NOT NULL REFERENCES webos_files.content, PRIMARY KEY(book,path)
);
CREATE TABLE webos_property.attachment_ref (
    book bigint, collection text, record_id webos_property.local_key, position integer CHECK(position>0),
    path text NOT NULL, metadata jsonb NOT NULL, PRIMARY KEY(book,collection,record_id,position),
    FOREIGN KEY(book,collection,record_id) REFERENCES webos_property.record,
    FOREIGN KEY(book,path) REFERENCES webos_property.attachment
);

-- Keep the native distinction between a missing property, null and an empty
-- array. Only the presence marker remains in the unconverted part of a record.
CREATE FUNCTION webos_property.mask(obj jsonb, keys text[]) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
 SELECT (obj-keys)||coalesce((SELECT jsonb_object_agg(k,'null'::jsonb) FROM unnest(keys) k WHERE obj?k),'{}');
$$;
CREATE FUNCTION webos_property.restore_fields(mask jsonb, values_to_apply jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
 SELECT mask||coalesce((SELECT jsonb_object_agg(key,value) FROM jsonb_each(values_to_apply) WHERE mask?key),'{}');
$$;
CREATE FUNCTION webos_property.iso_day(value jsonb) RETURNS date
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE day date; token text:=value#>>'{}';
BEGIN
    IF value IS NULL OR value='null' THEN RETURN NULL; END IF;
    IF jsonb_typeof(value)<>'string' OR token !~ '^[1-9][0-9]{3}-[0-9]{2}-[0-9]{2}$' THEN
        RAISE EXCEPTION 'Expected an ISO calendar date' USING ERRCODE='22023'; END IF;
    day:=make_date(substr(token,1,4)::integer,substr(token,6,2)::integer,substr(token,9,2)::integer);
    RETURN day;
EXCEPTION WHEN datetime_field_overflow THEN RAISE EXCEPTION 'Invalid calendar date' USING ERRCODE='22023';
END;
$$;

-- This set-returning function is used only during import, before the masked
-- model is stored. "position" is a native array position in its collection.
CREATE FUNCTION webos_property.input_rows(collections jsonb)
RETURNS TABLE(collection text, data jsonb, seq bigint)
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
    SELECT c.key,r.value,r.n FROM jsonb_each(collections) c,
        LATERAL jsonb_array_elements(c.value) WITH ORDINALITY r(value,n);
$$;

CREATE FUNCTION webos_property.import_book(snap bigint, local_book text, pos integer, wrapper jsonb, doc jsonb, files jsonb)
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
    INSERT INTO webos_property.lease(book,id,unit,starts,ends,deposit,lease_type,draft)
        SELECT b,r->>'id',r->>'unitId',webos_property.iso_day(r->'start'),webos_property.iso_day(r->'end'),
               (r->>'deposit')::numeric,r->>'type',(r->>'draft')::boolean
          FROM jsonb_array_elements(collections->'leases') r;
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

CREATE VIEW webos_property.charge_export AS SELECT c.book,c.lease,c.position,
    webos_property.restore_fields(c.remainder,jsonb_build_object('accountId',c.account,'amount',c.amount,'day',c.due_day,
        'start',to_char(c.starts,'YYYY-MM-DD'),'end',to_char(c.ends,'YYYY-MM-DD'),
        'postedThrough',to_char(c.posted_through,'YYYY-MM-DD'),'memo',c.memo))||jsonb_build_object('id',c.id) AS value
    FROM webos_property.recurring_charge c;

CREATE VIEW webos_property.record_export AS SELECT r.book,r.collection,r.position,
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

CREATE FUNCTION webos_property.export_book(b webos_property.book) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT (CASE WHEN b.currency IS NULL THEN b.header ELSE jsonb_set(b.header,'{settings,currency}',to_jsonb(b.currency)) END)
        ||jsonb_build_object('collections',coalesce((SELECT jsonb_object_agg(c.name,coalesce((
            SELECT jsonb_agg(r.value ORDER BY r.position) FROM webos_property.record_export r
             WHERE r.book=b.book AND r.collection=c.name),'[]')) FROM webos_property.collection c WHERE c.book=b.book),'{}'));
$$;

CREATE FUNCTION webos_property.export_snapshot(snap bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT CASE WHEN n.header IS NULL THEN
          (SELECT webos_property.export_book(b) FROM webos_property.book b WHERE b.snapshot=snap)
        ELSE n.header||jsonb_build_object('activeBookId',(SELECT a.local_id FROM webos_property.active_book a WHERE a.snapshot=snap),'books',(SELECT jsonb_agg(b.wrapper||jsonb_build_object('id',b.local_id,
            'backup',webos_property.export_book(b)) ORDER BY b.position) FROM webos_property.book b WHERE b.snapshot=snap))
        END || jsonb_build_object('projectId',n.native_id) || CASE WHEN n.has_files THEN jsonb_build_object('files',coalesce((
            SELECT jsonb_object_agg(a.path,replace(encode(c.bytes,'base64'),chr(10),''))
              FROM webos_property.book b JOIN webos_property.attachment a USING(book) JOIN webos_files.content c USING(digest)
             WHERE b.snapshot=snap),'{}')) ELSE '{}'::jsonb END
      FROM webos_property.native_revision n WHERE n.snapshot=snap;
$$;

CREATE FUNCTION webos_property.import_revision(owner_id text, file_id uuid, version_number bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text; doc jsonb; snap bigint; b record; portfolio boolean; files jsonb;
BEGIN
    SELECT convert_from(c.bytes,'UTF8') INTO STRICT raw FROM webos_files.revision r JOIN webos_files.content c USING(digest)
      WHERE (r.subject,r.id,r.ordinal)=(owner_id,file_id,version_number);
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE EXCEPTION 'Invalid project JSON' USING ERRCODE='22023'; END IF;
    doc:=raw::jsonb;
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

CREATE FUNCTION webos_property.capture_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE tracked boolean; enabled boolean;
BEGIN
    SELECT EXISTS(SELECT FROM webos_property.native_revision WHERE owner_subject=NEW.subject AND item=NEW.id) INTO tracked;
    IF NOT tracked AND NOT EXISTS (SELECT FROM webos_files.location WHERE subject=NEW.subject AND id=NEW.id
        AND lower(name) LIKE '%.propertymgmt') THEN RETURN NEW; END IF;
    PERFORM FROM webos_property.native_access WHERE subject=NEW.subject FOR SHARE;
    enabled:=FOUND;
    IF enabled THEN PERFORM webos_property.import_revision(NEW.subject,NEW.id,NEW.ordinal);
    ELSIF tracked THEN RAISE EXCEPTION 'Native project write unavailable' USING ERRCODE='42501'; END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER property_native_revision AFTER INSERT ON webos_files.revision
    FOR EACH ROW EXECUTE FUNCTION webos_property.capture_revision();

CREATE FUNCTION webos_property.adopt_location() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE version_number bigint;
BEGIN
    IF lower(NEW.name) NOT LIKE '%.propertymgmt' THEN RETURN NEW; END IF;
    PERFORM FROM webos_property.native_access WHERE subject=NEW.subject FOR SHARE;
    IF NOT FOUND THEN RETURN NEW; END IF;
    SELECT max(ordinal) INTO version_number FROM webos_files.revision WHERE subject=NEW.subject AND id=NEW.id;
    IF version_number IS NOT NULL AND NOT EXISTS (SELECT FROM webos_property.native_revision
      WHERE (owner_subject,item,ordinal)=(NEW.subject,NEW.id,version_number)) THEN
        PERFORM webos_property.import_revision(NEW.subject,NEW.id,version_number);
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER adopt_property_name AFTER UPDATE OF name ON webos_files.location
    FOR EACH ROW EXECUTE FUNCTION webos_property.adopt_location();

-- Operator activation runs under the same write fence as Files mutations. Each
-- current native file must reconstruct before the account changes mode.
CREATE FUNCTION webos_property.enable_native(owner_id text) RETURNS integer
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE entry record; imported integer:=0;
BEGIN
    PERFORM pg_advisory_xact_lock(4831,0);
    INSERT INTO webos_property.native_access VALUES(owner_id) ON CONFLICT DO NOTHING;
    FOR entry IN SELECT e.id,e.ordinal FROM webos_files.current_entry e WHERE e.subject=owner_id AND NOT e.directory
        AND lower(e.name) LIKE '%.propertymgmt' AND NOT EXISTS(SELECT FROM webos_property.native_revision r
            WHERE (r.owner_subject,r.item,r.ordinal)=(e.subject,e.id,e.ordinal)) LOOP
        PERFORM webos_property.import_revision(owner_id,entry.id,entry.ordinal);
        imported:=imported+1;
    END LOOP;
    RETURN imported;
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
    SELECT convert_from(bytes,'UTF8') INTO STRICT raw FROM webos_files.content WHERE digest=entry.digest;
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN
        RAISE EXCEPTION 'Invalid property project' USING ERRCODE='22023';
    END IF;
    RETURN raw::jsonb;
END;
$$;

-- Used by the signed Files reader after resolving a specific path and revision.
CREATE FUNCTION webos_property.open_native(names text[], file_id uuid, wanted bigint) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); snap bigint; entry record;
BEGIN
    SELECT snapshot INTO snap FROM webos_property.native_revision WHERE (owner_subject,item,ordinal)=(who,file_id,wanted);
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM FROM webos_property.native_access WHERE subject=who FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Native project unavailable' USING ERRCODE='42501'; END IF;
    SELECT * INTO STRICT entry FROM webos_files.file_info(names);
    IF (entry.id,entry.ordinal) IS DISTINCT FROM (file_id,wanted) THEN
        RAISE EXCEPTION 'File revision changed' USING ERRCODE='WF409'; END IF;
    RETURN webos_property.export_snapshot(snap)::text;
END;
$$;
DO $$
DECLARE tab text;
BEGIN
    FOREACH tab IN ARRAY ARRAY['native_access','native_revision','book','collection','record','unit','lease','lease_tenant',
         'property','ownership','contact','active_book','recurring_charge','attachment','attachment_ref','posting','posting_line'] LOOP
        EXECUTE format('ALTER TABLE webos_property.%I ENABLE ROW LEVEL SECURITY',tab);
    END LOOP;
END;
$$;
-- Earlier public gateway commands have named runtime grants that are preserved.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA webos_property FROM PUBLIC;
COMMIT;
