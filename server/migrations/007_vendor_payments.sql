BEGIN;
SELECT pg_advisory_xact_lock(4831,0);

CREATE TABLE webos_property.vendor_bill (
    book bigint, bill webos_property.local_key, vendor webos_property.local_key NOT NULL,
    collection text GENERATED ALWAYS AS ('vendors') STORED,
    PRIMARY KEY (book,bill), FOREIGN KEY (book,bill) REFERENCES webos_property.posting,
    FOREIGN KEY (book,collection,vendor) REFERENCES webos_property.record
);
CREATE TABLE webos_property.vendor_payment (
    book bigint, payment webos_property.local_key, bank webos_property.local_key NOT NULL,
    vendor webos_property.local_key NOT NULL, vendor_collection text GENERATED ALWAYS AS ('vendors') STORED,
    collection text GENERATED ALWAYS AS ('accounts') STORED,
    PRIMARY KEY (book,payment), FOREIGN KEY (book,payment) REFERENCES webos_property.posting,
    FOREIGN KEY (book,collection,bank) REFERENCES webos_property.record,
    FOREIGN KEY (book,vendor_collection,vendor) REFERENCES webos_property.record
);
-- One remittance can settle several bills. A single bill can be paid over
-- several remittances. A payable line applies to exactly one of these pairs.
CREATE TABLE webos_property.bill_allocation (
    book bigint, payment webos_property.local_key, bill webos_property.local_key,
    position integer NOT NULL CHECK(position>0),
    PRIMARY KEY(book,payment,bill), UNIQUE(book,payment,position),
    FOREIGN KEY(book,payment) REFERENCES webos_property.vendor_payment,
    FOREIGN KEY(book,bill) REFERENCES webos_property.vendor_bill
);
CREATE TABLE webos_property.bill_allocation_line (
    book bigint, payment webos_property.local_key, line_position integer, bill webos_property.local_key NOT NULL,
    PRIMARY KEY(book,payment,line_position),
    FOREIGN KEY(book,payment,line_position) REFERENCES webos_property.posting_line,
    FOREIGN KEY(book,payment,bill) REFERENCES webos_property.bill_allocation
);
CREATE INDEX bill_allocation_by_bill ON webos_property.bill_allocation(book,bill);
ALTER TABLE webos_property.vendor_bill ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.vendor_payment ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.bill_allocation ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.bill_allocation_line ENABLE ROW LEVEL SECURITY;

CREATE VIEW webos_property.bill_allocation_amount AS
SELECT a.book,a.payment,a.bill,a.position,sum(l.amount) AS amount
  FROM webos_property.bill_allocation a
  JOIN webos_property.bill_allocation_line x USING(book,payment,bill)
  JOIN webos_property.posting_line l ON (l.book,l.posting,l.position)=(x.book,x.payment,x.line_position)
 GROUP BY a.book,a.payment,a.bill,a.position;

CREATE FUNCTION webos_property.import_vendor_payments(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM webos_property.posting WHERE book=b AND kind IN ('bill','bill-payment')) THEN RETURN; END IF;
    INSERT INTO webos_property.vendor_bill(book,bill,vendor)
        SELECT b,p.id,r.remainder->>'vendorId' FROM webos_property.posting p
        JOIN webos_property.record r USING(book,collection,id) WHERE p.book=b AND p.kind='bill';
    INSERT INTO webos_property.vendor_payment(book,payment,bank,vendor)
        SELECT b,p.id,r.remainder->>'bankAccountId',r.remainder->>'vendorId' FROM webos_property.posting p
        JOIN webos_property.record r USING(book,collection,id) WHERE p.book=b AND p.kind='bill-payment';
    INSERT INTO webos_property.bill_allocation
        SELECT b,p.id,a.value->>'billId',a.n FROM webos_property.posting p
        JOIN webos_property.record r USING(book,collection,id)
        CROSS JOIN LATERAL jsonb_array_elements(r.remainder->'allocations') WITH ORDINALITY a(value,n)
        WHERE p.book=b AND p.kind='bill-payment';

    -- acc-ap is the native chart's system accounts-payable ID. All bank,
    -- vendor, bill, payment and property IDs come from this particular book.
    INSERT INTO webos_property.bill_allocation_line
        SELECT b,p.payment,l.position,l.remainder->>'billId' FROM webos_property.vendor_payment p
        JOIN webos_property.posting_line l ON (l.book,l.posting)=(p.book,p.payment)
        WHERE p.book=b AND l.account='acc-ap';
    IF EXISTS (SELECT FROM webos_property.vendor_payment p JOIN webos_property.record a
        ON (a.book,a.collection,a.id)=(p.book,'accounts',p.bank) WHERE p.book=b
          AND (a.remainder->'bank' IS DISTINCT FROM 'true'::jsonb OR p.bank='acc-ap'
            OR NOT EXISTS (SELECT FROM webos_property.bill_allocation x WHERE (x.book,x.payment)=(p.book,p.payment))))
    OR EXISTS (SELECT FROM webos_property.vendor_payment p
        JOIN webos_property.posting_line l ON (l.book,l.posting)=(p.book,p.payment) WHERE p.book=b AND
        ((l.account='acc-ap' AND l.amount<=0) OR
         (l.account<>'acc-ap' AND (l.account<>p.bank OR l.amount>=0 OR l.remainder->>'billId' IS NOT NULL))))
    OR EXISTS (SELECT FROM webos_property.vendor_bill v WHERE v.book=b AND NOT EXISTS
        (SELECT FROM webos_property.posting_line l WHERE (l.book,l.posting,l.account)=(v.book,v.bill,'acc-ap')
          GROUP BY l.posting HAVING max(l.amount)<0))
    THEN RAISE EXCEPTION 'Invalid payable or payment bank lines' USING ERRCODE='22023'; END IF;

    -- Read each declared amount before masking the source. It must equal the
    -- sum of that bill's own applied lines across all its rental locations.
    IF EXISTS (SELECT FROM webos_property.bill_allocation a
        JOIN webos_property.vendor_bill v USING(book,bill)
        JOIN webos_property.posting p ON (p.book,p.id)=(a.book,a.payment)
        JOIN webos_property.record r ON (r.book,r.collection,r.id)=(p.book,p.collection,p.id)
        LEFT JOIN webos_property.bill_allocation_amount total ON (total.book,total.payment,total.bill)=(a.book,a.payment,a.bill)
        WHERE a.book=b AND ((NOT coalesce((r.remainder->>'voided')::boolean,false) AND r.remainder->>'vendorId' IS DISTINCT FROM v.vendor)
          OR total.amount IS NULL OR (r.remainder->'allocations'->(a.position-1)->'amount') IS DISTINCT FROM to_jsonb(total.amount)))
    THEN RAISE EXCEPTION 'Bill allocation vendor or amount differs from its payable lines' USING ERRCODE='22023'; END IF;

    IF EXISTS (SELECT FROM webos_property.vendor_payment p JOIN webos_property.posting_line l
          ON (l.book,l.posting)=(p.book,p.payment) WHERE p.book=b
          GROUP BY p.payment,l.remainder->>'propertyId',l.remainder->>'unitId' HAVING sum(l.amount)<>0) THEN
        RAISE EXCEPTION 'Bank and payable lines differ at a rental location' USING ERRCODE='22023'; END IF;
    IF EXISTS (
        WITH applied AS (
            SELECT x.bill,l.remainder->>'propertyId' AS site,l.remainder->>'unitId' AS unit,l.amount
              FROM webos_property.bill_allocation_line x JOIN webos_property.posting_line l
                ON (l.book,l.posting,l.position)=(x.book,x.payment,x.line_position)
              JOIN webos_property.posting p ON (p.book,p.id)=(x.book,x.payment)
              JOIN webos_property.record r ON (r.book,r.collection,r.id)=(p.book,p.collection,p.id)
             WHERE x.book=b AND NOT coalesce((r.remainder->>'voided')::boolean,false)
            UNION ALL
            SELECT v.bill,l.remainder->>'propertyId',l.remainder->>'unitId',l.amount FROM webos_property.vendor_bill v
              JOIN webos_property.posting_line l ON (l.book,l.posting,l.account)=(v.book,v.bill,'acc-ap')
              JOIN webos_property.posting p ON (p.book,p.id)=(v.book,v.bill)
              JOIN webos_property.record r ON (r.book,r.collection,r.id)=(p.book,p.collection,p.id)
             WHERE v.book=b AND NOT coalesce((r.remainder->>'voided')::boolean,false)
        ) SELECT FROM applied GROUP BY bill,site,unit HAVING sum(amount)>0)
    THEN RAISE EXCEPTION 'Active settlements exceed the vendor bill at a rental location' USING ERRCODE='22023'; END IF;

    UPDATE webos_property.posting_line l SET remainder=webos_property.mask(l.remainder,
        CASE WHEN p.kind='bill-payment' AND l.account='acc-ap' THEN ARRAY['vendorId','billId'] ELSE ARRAY['vendorId'] END)
        FROM webos_property.posting p WHERE (p.book,p.id)=(l.book,l.posting) AND p.book=b AND p.kind IN ('bill','bill-payment');
    UPDATE webos_property.record r SET remainder=webos_property.mask(r.remainder,
        CASE WHEN p.kind='bill-payment' THEN ARRAY['vendorId','bankAccountId','allocations'] ELSE ARRAY['vendorId'] END)
        FROM webos_property.posting p WHERE (p.book,p.collection,p.id)=(r.book,r.collection,r.id)
          AND p.book=b AND p.kind IN ('bill','bill-payment');
END;
$$;
REVOKE ALL ON FUNCTION webos_property.import_vendor_payments(bigint) FROM PUBLIC;

CREATE FUNCTION webos_property.vendor_posting_fields(p webos_property.posting) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    WITH party AS (
        SELECT v.vendor FROM webos_property.vendor_bill v WHERE (v.book,v.bill)=(p.book,p.id)
        UNION ALL
        SELECT v.vendor FROM webos_property.vendor_payment v WHERE (v.book,v.payment)=(p.book,p.id)
    ) SELECT jsonb_build_object('vendorId',party.vendor,'kind',p.kind,'date',to_char(p.posting_date,'YYYY-MM-DD'),'lines',
        (SELECT jsonb_agg(webos_property.restore_fields(l.remainder,jsonb_build_object('vendorId',party.vendor)||CASE WHEN x.bill IS NOT NULL THEN jsonb_build_object('billId',x.bill) ELSE '{}'::jsonb END)
             ||jsonb_build_object('accountId',l.account,'amount',l.amount) ORDER BY l.position)
         FROM webos_property.posting_line l LEFT JOIN webos_property.bill_allocation_line x
           ON (x.book,x.payment,x.line_position)=(l.book,l.posting,l.position) WHERE (l.book,l.posting)=(p.book,p.id)))
        ||CASE WHEN p.kind='bill-payment' THEN jsonb_build_object('bankAccountId',
            (SELECT bank FROM webos_property.vendor_payment v WHERE (v.book,v.payment)=(p.book,p.id)),
            'allocations',(SELECT jsonb_agg(jsonb_build_object('billId',a.bill,'amount',a.amount) ORDER BY a.position)
                FROM webos_property.bill_allocation_amount a WHERE (a.book,a.payment)=(p.book,p.id))) ELSE '{}'::jsonb END
        FROM party;
$$;
REVOKE ALL ON FUNCTION webos_property.vendor_posting_fields(webos_property.posting) FROM PUBLIC;

CREATE OR REPLACE VIEW webos_property.record_export_base AS SELECT r.book,r.collection,r.position,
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
                FROM webos_property.lease_space s WHERE s.book=r.book AND s.lease=r.id AND s.position>1),'[]'),
            'guarantees',coalesce((SELECT jsonb_agg(jsonb_build_object('partyId',g.party,'unitId',g.unit) ORDER BY g.position)
                FROM webos_property.lease_guarantee g WHERE (g.book,g.lease)=(r.book,r.id)),'[]'),
            'tenantIds',coalesce((SELECT jsonb_agg(t.tenant ORDER BY t.position) FROM webos_property.lease_tenant t
                WHERE (t.book,t.lease)=(r.book,r.id)),'[]'),
            'recurring',coalesce((SELECT jsonb_agg(c.value ORDER BY c.position) FROM webos_property.charge_export c
                WHERE (c.book,c.lease)=(r.book,r.id)),'[]'))
        WHEN p.kind IN ('bill','bill-payment') THEN webos_property.vendor_posting_fields(p)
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

CREATE OR REPLACE FUNCTION webos_property.import_book(snap bigint,local_book text,pos integer,wrapper jsonb,doc jsonb,files jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE b bigint;
BEGIN
    PERFORM webos_property.import_book_records(snap,local_book,pos,wrapper,doc,files);
    SELECT book INTO STRICT b FROM webos_property.book WHERE snapshot=snap AND local_id=local_book;
    PERFORM webos_property.import_vendor_payments(b);
    PERFORM webos_property.import_reconciliations(b);
END;
$$;
DO $$
DECLARE b bigint;
BEGIN
    FOR b IN SELECT DISTINCT book FROM webos_property.posting WHERE kind IN ('bill','bill-payment') LOOP
        PERFORM webos_property.import_vendor_payments(b);
    END LOOP;
    IF EXISTS (SELECT FROM webos_property.native_revision n JOIN webos_files.revision v
        ON (v.subject,v.id,v.ordinal)=(n.owner_subject,n.item,n.ordinal) JOIN webos_files.content c USING(digest)
        WHERE EXISTS (SELECT FROM webos_property.book k JOIN webos_property.vendor_bill v USING(book) WHERE k.snapshot=n.snapshot)
          AND webos_property.export_snapshot(n.snapshot) IS DISTINCT FROM convert_from(c.bytes,'UTF8')::jsonb)
    THEN RAISE EXCEPTION 'Historical vendor payments did not reconstruct'; END IF;
END;
$$;
COMMIT;
