BEGIN;
SELECT pg_advisory_xact_lock(4831,0);
-- Rent retains its original financial signature. A vendor signature also covers the bill allocation and work order.
CREATE FUNCTION webos_property.financial_events(b bigint,family text)
RETURNS TABLE(source_key text,kind text,day date,party text,bank text,reference text,voided boolean,voided_at text,lines jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT * FROM webos_property.rent_events(b) WHERE family='rent'
    UNION ALL
    SELECT p.id::text,p.kind,p.posting_date,coalesce(v.vendor,pay.vendor)::text,pay.bank::text,nullif(btrim(r.remainder->>'ref'),''),
        coalesce((r.remainder->>'voided')::boolean,false),r.remainder->>'voidedAt',
        (SELECT jsonb_agg(jsonb_build_array(l.account,l.amount,l.remainder->>'propertyId',l.remainder->>'unitId',
             r.remainder->>'workOrderId',x.bill,l.remainder->>'memo') ORDER BY l.position)
         FROM webos_property.posting_line l LEFT JOIN webos_property.bill_allocation_line x
         ON (x.book,x.payment,x.line_position)=(l.book,l.posting,l.position) WHERE (l.book,l.posting)=(p.book,p.id))
    FROM webos_property.posting p JOIN webos_property.record r USING(book,collection,id)
    LEFT JOIN webos_property.vendor_bill v ON (v.book,v.bill)=(p.book,p.id)
    LEFT JOIN webos_property.vendor_payment pay ON (pay.book,pay.payment)=(p.book,p.id)
    WHERE family='vendor' AND p.book=b AND (v.bill IS NOT NULL OR pay.payment IS NOT NULL);
$$;

CREATE FUNCTION webos_property.configure_postings(family text,team uuid,src text[],src_rev text,src_book text,dst text[],dst_rev text,dst_book text,
   mapping jsonb,bank_reference_domain text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.manager(team); source_project_id uuid; destination_id uuid; source_file record; dest_file record;
    src_row webos_property.book; dst_row webos_accounting.book; ch webos_accounting.route; native text;
BEGIN
    IF family NOT IN ('rent','vendor') OR family IS NULL THEN
        RAISE EXCEPTION 'Unknown posting purpose' USING ERRCODE='22023'; END IF;
    IF NOT webos_files.preview_available('property-management') THEN RAISE EXCEPTION 'Property preview unavailable' USING ERRCODE='42501'; END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    IF lower(src[cardinality(src)]) NOT LIKE '%.propertymgmt' OR jsonb_typeof(mapping) IS DISTINCT FROM 'object'
        OR mapping='{}' OR EXISTS(SELECT FROM jsonb_each(mapping) m WHERE jsonb_typeof(m.value)<>'string')
    THEN RAISE EXCEPTION 'Source file and account mapping required' USING ERRCODE='22023'; END IF;
    source_project_id:=webos_teams.bind_project(team,src,src_rev,'property-management');
    destination_id:=webos_accounting.bind_book(team,dst,dst_rev);
    SELECT * INTO STRICT source_file FROM webos_files.file_info(src);
    SELECT * INTO STRICT dest_file FROM webos_files.file_info(dst);
    SELECT b.* INTO src_row FROM webos_property.native_revision n JOIN webos_property.book b USING(snapshot)
        WHERE (n.owner_subject,n.item,n.ordinal,b.local_id)=(who,source_file.id,source_file.ordinal,src_book);
    SELECT b.* INTO dst_row FROM webos_accounting.snapshot n JOIN webos_accounting.book b USING(snapshot)
        WHERE (n.owner_subject,n.item,n.ordinal,b.local_id)=(who,dest_file.id,dest_file.ordinal,dst_book);
    IF src_row.book IS NULL OR dst_row.book IS NULL OR coalesce(src_row.currency,'USD')<>coalesce(dst_row.backup_header#>>'{settings,currency}','USD')
       OR EXISTS(SELECT FROM jsonb_each_text(mapping) m WHERE NOT EXISTS(SELECT FROM webos_property.record a
           WHERE (a.book,a.collection,a.id)=(src_row.book,'accounts',m.key)) OR NOT EXISTS(SELECT FROM webos_accounting.record a
           WHERE (a.book,a.collection,a.id)=(dst_row.book,'accounts',m.value) AND coalesce((a.fields->>'active')::boolean,true)))
    THEN RAISE EXCEPTION 'Book, currency or account mapping unavailable' USING ERRCODE='22023'; END IF;
    IF family='vendor' AND (NOT EXISTS(SELECT FROM webos_accounting.record a WHERE
        (a.book,a.collection,a.id)=(dst_row.book,'accounts',mapping->>'acc-ap') AND a.fields->>'type'='ap')
        OR NOT EXISTS(SELECT FROM jsonb_each_text(mapping) m JOIN webos_property.record s
          ON (s.book,s.collection,s.id)=(src_row.book,'accounts',m.key) JOIN webos_accounting.record a
          ON (a.book,a.collection,a.id)=(dst_row.book,'accounts',m.value)
          WHERE s.remainder->'bank'='true'::jsonb AND a.fields->>'type'='bank')
        OR EXISTS(SELECT FROM jsonb_each_text(mapping) m JOIN webos_property.record s
          ON (s.book,s.collection,s.id)=(src_row.book,'accounts',m.key) JOIN webos_accounting.record a
          ON (a.book,a.collection,a.id)=(dst_row.book,'accounts',m.value)
          WHERE (m.key<>'acc-ap' AND a.fields->>'type'='ap') OR
             ((s.remainder->'bank'='true'::jsonb) IS TRUE)<>(a.fields->>'type'='bank')))
    THEN RAISE EXCEPTION 'Choose matching payable and bank accounts for vendor postings' USING ERRCODE='22023'; END IF;
    SELECT * INTO ch FROM webos_accounting.route WHERE (business,source_project,source_book,purpose)=(team,source_project_id,src_book,family);
    IF FOUND THEN
        IF (ch.destination,ch.destination_book,ch.reference_domain) IS DISTINCT FROM (destination_id,dst_book,bank_reference_domain)
            OR mapping IS DISTINCT FROM (SELECT jsonb_object_agg(source_account,target_account) FROM webos_accounting.account_mapping WHERE route=ch.route)
        THEN RAISE EXCEPTION 'Existing posting route differs' USING ERRCODE='WF409'; END IF;
        RETURN ch.route;
    END IF;
    INSERT INTO webos_accounting.route(business,source_project,source_book,destination,destination_book,starting_ordinal,reference_domain,purpose)
      VALUES(team,source_project_id,src_book,destination_id,dst_book,source_file.ordinal,bank_reference_domain,family) RETURNING * INTO ch;
    INSERT INTO webos_accounting.account_mapping SELECT ch.route,m.key,m.value FROM jsonb_each_text(mapping) m;
    INSERT INTO webos_accounting.source_decision(route,source_key,signature,canonical)
      SELECT DISTINCT ch.route,t.source_key,'opening',NULL::uuid FROM webos_property.native_revision n JOIN webos_property.book b USING(snapshot)
       CROSS JOIN LATERAL webos_property.financial_events(b.book,family) t WHERE (n.owner_subject,n.item,b.local_id)=(who,source_file.id,src_book);
    RETURN ch.route;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.route_rent(team uuid,src text[],src_rev text,src_book text,dst text[],dst_rev text,dst_book text,
    mapping jsonb,bank_reference_domain text DEFAULT NULL) RETURNS uuid
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT webos_property.configure_postings('rent',team,src,src_rev,src_book,dst,dst_rev,dst_book,mapping,bank_reference_domain);
$$;

CREATE OR REPLACE FUNCTION webos_property.enqueue_rent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE ch webos_accounting.route; b webos_property.book; tx record; known webos_accounting.source_decision;
    sign text; mapped jsonb; original webos_accounting.event; queued uuid; bank_id text; undo uuid; historical boolean; authorized boolean:=false;
BEGIN
    FOR ch IN SELECT r.* FROM webos_teams.project p JOIN webos_accounting.route r
       ON (r.business,r.source_project)=(p.business,p.project) WHERE (p.owner_subject,p.item,p.kind)=(NEW.subject,NEW.id,'property-management') LOOP
        authorized:=false;
        SELECT EXISTS(SELECT FROM webos_files.revision prior WHERE
            (prior.subject,prior.id,prior.digest)=(NEW.subject,NEW.id,NEW.digest) AND prior.ordinal<NEW.ordinal) INTO historical;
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
            AND NOT historical
        THEN RAISE EXCEPTION 'Removed posting requires a linked correction' USING ERRCODE='WF409'; END IF;
        FOR tx IN SELECT * FROM webos_property.financial_events(b.book,ch.purpose) ORDER BY CASE WHEN kind='bill-payment' AND voided THEN 0 WHEN kind='bill' THEN 1 ELSE 2 END,source_key LOOP
            sign:=encode(sha256(convert_to(jsonb_build_array(tx.kind,tx.day,b.currency,tx.party,tx.bank,tx.reference,tx.lines)::text,'UTF8')),'hex');
            SELECT * INTO known FROM webos_accounting.source_decision d WHERE (d.route,d.source_key)=(ch.route,tx.source_key);
            IF FOUND THEN
                IF known.canonical IS NULL THEN CONTINUE; END IF;
                IF known.signature<>sign THEN RAISE EXCEPTION 'Routed posting requires a linked correction' USING ERRCODE='WF409'; END IF;
                IF NOT tx.voided THEN
                    IF NOT historical AND EXISTS(SELECT FROM webos_accounting.event WHERE reverses=known.canonical)
                       AND EXISTS(SELECT FROM webos_property.native_revision n JOIN webos_property.book prev USING(snapshot)
                          CROSS JOIN LATERAL webos_property.financial_events(prev.book,ch.purpose) prior
                          WHERE (n.owner_subject,n.item,n.ordinal,prev.local_id)=(NEW.subject,NEW.id,NEW.ordinal-1,ch.source_book)
                            AND prior.source_key=tx.source_key AND prior.voided)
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

REVOKE ALL ON FUNCTION webos_property.financial_events(bigint,text),
    webos_property.configure_postings(text,uuid,text[],text,text,text[],text,text,jsonb,text) FROM PUBLIC;
COMMIT;
