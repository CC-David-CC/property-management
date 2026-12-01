BEGIN;

-- Array presence is independent from its members. Keep the distinction
-- between an empty list and an absent field or legacy scalar note.
CREATE TABLE webos_property.record_list (
    book bigint, collection text, record_id webos_property.local_key, field text,
    PRIMARY KEY(book,collection,record_id,field),
    FOREIGN KEY(book,collection,record_id) REFERENCES webos_property.record,
    CHECK (field='notes' OR (collection,field) IN
        (('properties','amenities'),('workOrders','items'),('inspections','areas')))
);
CREATE TABLE webos_property.record_list_entry (
    book bigint, collection text, record_id webos_property.local_key, field text,
    position integer CHECK(position>0), value jsonb NOT NULL,
    PRIMARY KEY(book,collection,record_id,field,position),
    FOREIGN KEY(book,collection,record_id,field) REFERENCES webos_property.record_list,
    CHECK (CASE WHEN field='amenities' THEN jsonb_typeof(value)='string'
                ELSE jsonb_typeof(value)='object' AND NOT jsonb_path_exists(value,
                    'strict $.* ? (@.type() == "array" || @.type() == "object")') END)
);
CREATE TABLE webos_property.book_list (
    book bigint REFERENCES webos_property.book, field text, PRIMARY KEY(book,field),
    CHECK(field IN ('leadSources','taskCategories','vendorCategories'))
);
CREATE TABLE webos_property.book_list_entry (
    book bigint, field text, position integer CHECK(position>0), value jsonb NOT NULL,
    PRIMARY KEY(book,field,position), FOREIGN KEY(book,field) REFERENCES webos_property.book_list,
    CHECK(jsonb_typeof(value)='string')
);

CREATE TABLE webos_property.budget_line (
    book bigint, budget webos_property.local_key, account webos_property.local_key,
    position integer NOT NULL CHECK(position>0), monthly webos_property.minor_units,
    has_months boolean NOT NULL, metadata jsonb NOT NULL,
    collection text GENERATED ALWAYS AS ('budgets') STORED,
    PRIMARY KEY(book,budget,account), UNIQUE(book,budget,position),
    FOREIGN KEY(book,collection,budget) REFERENCES webos_property.record,
    CHECK(NOT jsonb_path_exists(metadata,'strict $.* ? (@.type() == "array" || @.type() == "object")'))
);
CREATE TABLE webos_property.budget_month (
    book bigint, budget webos_property.local_key, account webos_property.local_key,
    month integer CHECK(month BETWEEN 1 AND 12), amount webos_property.minor_units,
    PRIMARY KEY(book,budget,account,month),
    FOREIGN KEY(book,budget,account) REFERENCES webos_property.budget_line
);
ALTER TABLE webos_property.record_list ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.record_list_entry ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.book_list ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.book_list_entry ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.budget_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.budget_month ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION webos_property.split_ordered_book_facts(target_book bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    INSERT INTO webos_property.record_list
        SELECT r.book,r.collection,r.id,field FROM webos_property.record r
        CROSS JOIN LATERAL jsonb_each(r.remainder) pair(field,body)
        WHERE r.book=target_book AND jsonb_typeof(body)='array' AND
            (field='notes' OR (r.collection,field) IN
                (('properties','amenities'),('workOrders','items'),('inspections','areas')));
    INSERT INTO webos_property.record_list_entry
        SELECT l.book,l.collection,l.record_id,l.field,m.position,m.value FROM webos_property.record_list l
        JOIN webos_property.record r ON (r.book,r.collection,r.id)=(l.book,l.collection,l.record_id)
        CROSS JOIN LATERAL jsonb_array_elements(r.remainder->l.field) WITH ORDINALITY m(value,position)
        WHERE l.book=target_book;
    UPDATE webos_property.record r SET remainder=r.remainder-found.fields FROM (
        SELECT book,collection,record_id,array_agg(field) AS fields FROM webos_property.record_list
        WHERE book=target_book GROUP BY book,collection,record_id
    ) found WHERE (r.book,r.collection,r.id)=(found.book,found.collection,found.record_id);

    INSERT INTO webos_property.book_list
        SELECT b.book,option.field FROM webos_property.book b
        CROSS JOIN LATERAL jsonb_each(CASE WHEN jsonb_typeof(b.header#>'{settings,lists}')='object'
                                       THEN b.header#>'{settings,lists}' END) option(field,body)
        WHERE b.book=target_book AND option.field IN ('leadSources','taskCategories','vendorCategories')
            AND jsonb_typeof(option.body)='array';
    INSERT INTO webos_property.book_list_entry
        SELECT l.book,l.field,m.position,m.value FROM webos_property.book_list l JOIN webos_property.book b USING(book)
        CROSS JOIN LATERAL jsonb_array_elements(b.header#>ARRAY['settings','lists',l.field]) WITH ORDINALITY m(value,position)
        WHERE l.book=target_book;
    UPDATE webos_property.book b SET header=jsonb_set(b.header,'{settings,lists}',(b.header#>'{settings,lists}')-found.fields)
        FROM (SELECT book,array_agg(field) AS fields FROM webos_property.book_list WHERE book=target_book GROUP BY book) found
        WHERE b.book=found.book;

    INSERT INTO webos_property.budget_line(book,budget,account,position,monthly,has_months,metadata)
        SELECT r.book,r.id,line.value->>'accountId',line.position,(line.value->>'monthly')::numeric,
               jsonb_typeof(line.value->'months') IS NOT DISTINCT FROM 'array',
               webos_property.mask(line.value-'accountId',ARRAY['monthly'])-
                 CASE WHEN jsonb_typeof(line.value->'months')='array' THEN ARRAY['months'] ELSE ARRAY[]::text[] END
        FROM webos_property.record r CROSS JOIN LATERAL
               jsonb_array_elements(CASE WHEN jsonb_typeof(r.remainder->'lines')='array'
                   THEN r.remainder->'lines' END) WITH ORDINALITY line(value,position)
        WHERE r.book=target_book AND r.collection='budgets';
    INSERT INTO webos_property.budget_month
        SELECT l.book,l.budget,l.account,m.month,(m.amount#>>'{}')::numeric
        FROM webos_property.budget_line l JOIN webos_property.record r
          ON (r.book,r.collection,r.id)=(l.book,l.collection,l.budget)
        CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(r.remainder->'lines'->(l.position-1)->'months')='array'
            THEN r.remainder->'lines'->(l.position-1)->'months' END) WITH ORDINALITY m(amount,month)
        WHERE l.book=target_book;
    UPDATE webos_property.record SET remainder=jsonb_set(remainder,'{lines}','[]',false)
        WHERE book=target_book AND collection='budgets' AND jsonb_typeof(remainder->'lines')='array';
END;
$$;

-- Only the outer export view needs these children. Financial triggers keep
-- reading their normalized postings, allocations and reconciliation rows.
CREATE VIEW webos_property.ordered_record_export AS
SELECT r.book,r.collection,r.position,base.value
    || coalesce((SELECT jsonb_object_agg(l.field,coalesce((
            SELECT jsonb_agg(m.value ORDER BY m.position) FROM webos_property.record_list_entry m
            WHERE (m.book,m.collection,m.record_id,m.field)=(l.book,l.collection,l.record_id,l.field)),'[]'))
        FROM webos_property.record_list l WHERE (l.book,l.collection,l.record_id)=(r.book,r.collection,r.id)),'{}')
    || CASE WHEN r.collection='budgets' AND r.remainder->'lines'='[]'::jsonb THEN jsonb_build_object('lines',coalesce((
        SELECT jsonb_agg(webos_property.restore_fields(l.metadata,jsonb_build_object('monthly',l.monthly))
            || CASE WHEN l.has_months THEN jsonb_build_object('months',coalesce((
            SELECT jsonb_agg(m.amount ORDER BY m.month) FROM webos_property.budget_month m
            WHERE (m.book,m.budget,m.account)=(l.book,l.budget,l.account)),'[]')) ELSE '{}'::jsonb END
            ||jsonb_build_object('accountId',l.account) ORDER BY l.position)
        FROM webos_property.budget_line l WHERE (l.book,l.budget)=(r.book,r.id)),'[]')) ELSE '{}'::jsonb END AS value
FROM webos_property.record r JOIN webos_property.record_export base USING(book,collection,position);

CREATE OR REPLACE FUNCTION webos_property.export_book(b webos_property.book) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT (CASE WHEN b.currency IS NULL THEN o.header ELSE jsonb_set(o.header,'{settings,currency}',to_jsonb(b.currency)) END)
        ||jsonb_build_object('collections',coalesce((SELECT jsonb_object_agg(c.name,coalesce((
            SELECT jsonb_agg(r.value ORDER BY r.position) FROM webos_property.ordered_record_export r
             WHERE r.book=b.book AND r.collection=c.name),'[]')) FROM webos_property.collection c WHERE c.book=b.book),'{}'))
    FROM (SELECT coalesce(jsonb_set(b.header,'{settings,lists}',(b.header#>'{settings,lists}')||(
        SELECT jsonb_object_agg(l.field,coalesce((SELECT jsonb_agg(m.value ORDER BY m.position)
            FROM webos_property.book_list_entry m WHERE (m.book,m.field)=(l.book,l.field)),'[]'))
            FROM webos_property.book_list l WHERE l.book=b.book)),b.header) AS header) o;
$$;

ALTER FUNCTION webos_property.import_book(bigint,text,integer,jsonb,jsonb,jsonb) RENAME TO import_book_business_facts;
CREATE FUNCTION webos_property.import_book(snap bigint,local_book text,pos integer,wrapper jsonb,doc jsonb,files jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE target_book bigint;
BEGIN
    PERFORM webos_property.import_book_business_facts(snap,local_book,pos,wrapper,doc,files);
    SELECT b.book INTO STRICT target_book FROM webos_property.book b WHERE (b.snapshot,b.local_id)=(snap,local_book);
    PERFORM webos_property.split_ordered_book_facts(target_book);
END;
$$;

-- The archived source is the invariant for every historical snapshot.
DO $$
DECLARE b record; original jsonb;
BEGIN
    FOR b IN SELECT book FROM webos_property.book ORDER BY book LOOP
        PERFORM webos_property.split_ordered_book_facts(b.book);
    END LOOP;
    FOR b IN SELECT * FROM webos_property.native_revision ORDER BY snapshot LOOP
        original:=convert_from(webos_files.revision_bytes(b.owner_subject,b.item,b.ordinal),'UTF8')::jsonb;
        IF webos_property.export_snapshot(b.snapshot) IS DISTINCT FROM original THEN
            RAISE EXCEPTION 'Historical Property snapshot did not reconstruct: %',b.snapshot USING ERRCODE='22023';
        END IF;
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.split_ordered_book_facts(bigint),
    webos_property.import_book(bigint,text,integer,jsonb,jsonb,jsonb) FROM PUBLIC;
COMMIT;
