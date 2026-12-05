BEGIN;
SELECT pg_advisory_xact_lock(4831,0);

CREATE OR REPLACE FUNCTION webos_property.rent_events(b bigint)
RETURNS TABLE(source_key text,kind text,day date,lease text,bank text,reference text,voided boolean,voided_at text,lines jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT p.id::text,p.kind,p.posting_date,r.remainder->>'leaseId',r.remainder->>'bankAccountId',
      nullif(btrim(r.remainder->>'ref'),''),coalesce((r.remainder->>'voided')::boolean,false),r.remainder->>'voidedAt',
      (SELECT jsonb_agg(jsonb_build_array(l.account,l.amount,l.remainder->>'propertyId',l.remainder->>'unitId',l.remainder->>'forAccountId')
          || CASE WHEN p.kind IN ('charge','payment') THEN '[]'::jsonb ELSE jsonb_build_array(l.remainder->>'leaseId') END
          ORDER BY l.position) FROM webos_property.posting_line l WHERE (l.book,l.posting)=(p.book,p.id))
    FROM webos_property.posting p JOIN webos_property.record r USING(book,collection,id)
    JOIN webos_property.lease ls ON (ls.book,ls.id)=(p.book,r.remainder->>'leaseId')
    WHERE p.book=b AND (p.kind IN ('charge','payment','apply-deposit')
        OR (p.kind IN ('refund','credit','apply-prepayment') AND EXISTS(SELECT FROM webos_property.posting_line l
            WHERE (l.book,l.posting)=(p.book,p.id) AND (l.account='acc-deposits-held'
                OR (l.account='acc-ar' AND l.remainder->>'forAccountId'='acc-deposits-held'))))
        OR (p.kind='journal' AND (SELECT count(DISTINCT l.remainder->>'leaseId') FROM webos_property.posting_line l
                WHERE (l.book,l.posting)=(p.book,p.id) AND l.account='acc-deposits-held')>1
            AND NOT EXISTS(SELECT FROM webos_property.posting_line l WHERE (l.book,l.posting)=(p.book,p.id)
                AND (l.account<>'acc-deposits-held' OR l.remainder->>'leaseId' IS NULL))));
$$;

-- Previously mapped deposits may already have a billed receivable and a
-- matching liability. Their later receipts clear that receivable. A new
-- deposit starts the liability upon collection.
CREATE TABLE webos_property.legacy_lease_deposit (
    route uuid REFERENCES webos_accounting.route ON DELETE CASCADE,
    lease text,
    PRIMARY KEY(route,lease)
);
ALTER TABLE webos_property.legacy_lease_deposit ENABLE ROW LEVEL SECURITY;
INSERT INTO webos_property.legacy_lease_deposit
    SELECT DISTINCT ch.route,l.remainder->>'leaseId' FROM webos_accounting.route ch
    JOIN webos_teams.project p ON (p.business,p.project)=(ch.business,ch.source_project)
    JOIN webos_property.native_revision n ON (n.owner_subject,n.item)=(p.owner_subject,p.item)
    JOIN webos_property.book b ON (b.snapshot,b.local_id)=(n.snapshot,ch.source_book)
    JOIN webos_property.posting_line l ON l.book=b.book
    WHERE ch.purpose='rent' AND l.account='acc-deposits-held' AND l.remainder->>'leaseId' IS NOT NULL;

-- The earlier connector left these entries to the steward. Preserve the
-- opening treatment of their historical entries, including after restore.
INSERT INTO webos_accounting.source_decision(route,source_key,signature,canonical)
    SELECT DISTINCT ch.route,e.source_key,'opening',NULL::uuid FROM webos_accounting.route ch
    JOIN webos_teams.project p ON (p.business,p.project)=(ch.business,ch.source_project)
    JOIN webos_property.native_revision n ON (n.owner_subject,n.item)=(p.owner_subject,p.item)
    JOIN webos_property.book b ON (b.snapshot,b.local_id)=(n.snapshot,ch.source_book)
    CROSS JOIN LATERAL webos_property.rent_events(b.book) e
    WHERE ch.purpose='rent' AND e.kind NOT IN ('charge','payment')
    ON CONFLICT DO NOTHING;

CREATE FUNCTION webos_property.lease_deposit_position(b bigint)
RETURNS TABLE(lease text,day date,balance numeric)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    WITH daily AS (
        SELECT l.remainder->>'leaseId' AS lease,p.posting_date AS day,
          sum(CASE WHEN l.account='acc-deposits-held' THEN -l.amount ELSE 0 END) AS credited,
          sum(CASE WHEN l.account='acc-ar' THEN l.amount ELSE 0 END) AS unpaid
        FROM webos_property.posting_line l JOIN webos_property.posting p ON (p.book,p.id)=(l.book,l.posting)
        JOIN webos_property.record r ON (r.book,r.collection,r.id)=(p.book,p.collection,p.id)
        WHERE l.book=b AND l.remainder->>'leaseId' IS NOT NULL AND r.remainder->>'voided' IS DISTINCT FROM 'true'
          AND (l.account='acc-deposits-held' OR (l.account='acc-ar' AND l.remainder->>'forAccountId'='acc-deposits-held'))
        GROUP BY 1,2
    ) SELECT lease,day,sum(credited) OVER days - greatest(0,sum(unpaid) OVER days)
      FROM daily WINDOW days AS (PARTITION BY lease ORDER BY day ROWS UNBOUNDED PRECEDING)
$$;

CREATE FUNCTION webos_property.check_lease_deposit_position() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog SET jit=off AS $$
BEGIN
    IF NEW.codec IS DISTINCT FROM 'property-management/1-json-1' THEN RETURN NEW; END IF;
    IF EXISTS(SELECT FROM webos_property.native_revision n JOIN webos_property.book b USING(snapshot)
         CROSS JOIN LATERAL webos_property.lease_deposit_position(b.book) d
         WHERE (n.owner_subject,n.item,n.ordinal)=(NEW.subject,NEW.id,NEW.ordinal) AND d.balance<0
           AND d.balance<least(0,coalesce((SELECT p.balance FROM webos_property.native_revision n0
             JOIN webos_property.book b0 USING(snapshot)
             CROSS JOIN LATERAL webos_property.lease_deposit_position(b0.book) p
             WHERE (n0.owner_subject,n0.item,n0.ordinal,b0.local_id,p.lease)=(NEW.subject,NEW.id,NEW.ordinal-1,b.local_id,d.lease)
               AND p.day<=d.day ORDER BY p.day DESC LIMIT 1),0))) THEN
        RAISE EXCEPTION 'A lease cannot use more security deposit than it has collected on that date' USING ERRCODE='WF409';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER property_deposit_position AFTER INSERT ON webos_files.revision
    FOR EACH ROW EXECUTE FUNCTION webos_property.check_lease_deposit_position();

CREATE OR REPLACE FUNCTION webos_property.enqueue_rent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE ch webos_accounting.route; b webos_property.book; tx record; known webos_accounting.source_decision;
    sign text; mapped jsonb; original webos_accounting.event; queued uuid; bank_id text; undo uuid; authorized boolean;
    cash_deposit boolean; baseline_book bigint;
BEGIN
    FOR ch IN SELECT r.* FROM webos_teams.project p JOIN webos_accounting.route r
       ON (r.business,r.source_project)=(p.business,p.project) WHERE (p.owner_subject,p.item,p.kind)=(NEW.subject,NEW.id,'property-management') LOOP
        authorized:=false;
        SELECT k.* INTO b FROM webos_property.native_revision n JOIN webos_property.book k USING(snapshot)
         WHERE (n.owner_subject,n.item,n.ordinal,k.local_id)=(NEW.subject,NEW.id,NEW.ordinal,ch.source_book)
           AND n.native_id=(SELECT baseline.native_id FROM webos_property.native_revision baseline
                             WHERE (baseline.owner_subject,baseline.item,baseline.ordinal)=(NEW.subject,NEW.id,ch.starting_ordinal));
        IF NOT FOUND THEN RAISE EXCEPTION 'Routed Property book identity changed' USING ERRCODE='WF409'; END IF;
        SELECT k.book INTO STRICT baseline_book FROM webos_property.native_revision n JOIN webos_property.book k USING(snapshot)
            WHERE (n.owner_subject,n.item,n.ordinal,k.local_id)=(NEW.subject,NEW.id,ch.starting_ordinal,ch.source_book);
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
            cash_deposit:=ch.purpose='rent' AND tx.kind IN ('charge','credit','payment','apply-prepayment')
                AND EXISTS(SELECT FROM jsonb_array_elements(tx.lines) l
                    WHERE l->>0='acc-deposits-held' OR (l->>0='acc-ar' AND l->>4='acc-deposits-held'))
                AND NOT EXISTS(SELECT FROM webos_property.legacy_lease_deposit d WHERE (d.route,d.lease)=(ch.route,tx.party))
                AND NOT EXISTS(SELECT FROM webos_property.posting_line l WHERE (l.book,l.account,l.remainder->>'leaseId')=
                    (baseline_book,'acc-deposits-held',tx.party));
            SELECT jsonb_agg(jsonb_build_array(m.target_account,(l.v->>1)::bigint,
                      concat_ws(' / ',CASE WHEN ch.purpose='rent' THEN coalesce(l.v->>5,tx.party) ELSE tx.party END,
                          l.v->>2,l.v->>3,CASE WHEN ch.purpose='vendor' THEN l.v->>5 END)) ORDER BY l.n) INTO mapped
              FROM jsonb_array_elements(tx.lines) WITH ORDINALITY l(v,n)
              LEFT JOIN webos_accounting.account_mapping m ON m.route=ch.route AND m.source_account=CASE
                  WHEN cash_deposit AND tx.kind IN ('payment','apply-prepayment') AND l.v->>0='acc-ar'
                    AND l.v->>4='acc-deposits-held' THEN 'acc-deposits-held'
                  ELSE l.v->>0 END
              WHERE NOT (cash_deposit AND tx.kind IN ('charge','credit') AND (l.v->>0='acc-deposits-held'
                  OR (l.v->>0='acc-ar' AND coalesce(l.v->>4,'')='acc-deposits-held')));
            IF mapped IS NULL AND cash_deposit THEN
                INSERT INTO webos_accounting.source_decision VALUES(ch.route,tx.source_key,sign,NULL);
                CONTINUE;
            END IF;
            IF EXISTS (SELECT FROM jsonb_array_elements(mapped) l WHERE l->>0 IS NULL) THEN
                RAISE EXCEPTION 'Missing destination account for a posting' USING ERRCODE='22023'; END IF;
            SELECT m.target_account INTO bank_id FROM webos_accounting.account_mapping m WHERE (m.route,m.source_account)=(ch.route,tx.bank);
            queued:=webos_accounting.emit(ch,tx.source_key,NEW.ordinal,tx.kind,tx.day,coalesce(b.currency,'USD'),
                 concat_ws(' ',CASE tx.kind WHEN 'charge' THEN 'Lease charge' WHEN 'payment' THEN 'Lease receipt'
                    WHEN 'credit' THEN 'Lease deposit credit' WHEN 'apply-prepayment' THEN 'Prepayment applied to deposit'
                    WHEN 'apply-deposit' THEN 'Security deposit applied' WHEN 'refund' THEN 'Security deposit refund'
                    WHEN 'journal' THEN 'Security deposit transferred' WHEN 'bill' THEN 'Vendor bill' ELSE 'Vendor payment' END,
                    tx.party,tx.reference,CASE WHEN ch.purpose='rent' THEN (SELECT string_agg(n.name,', ' ORDER BY n.name)
                        FROM (SELECT DISTINCT concat_ws(' ',r.remainder->>'firstName',r.remainder->>'lastName') AS name
                          FROM webos_property.lease_tenant t JOIN webos_property.record r ON (r.book,r.collection,r.id)=(t.book,'tenants',t.tenant)
                          WHERE t.book=b.book AND (t.lease=tx.party OR tx.kind='journal' AND EXISTS(
                              SELECT FROM jsonb_array_elements(tx.lines) l WHERE l->>5=t.lease))) n) END),
                 mapped,CASE WHEN tx.kind IN ('payment','bill-payment','refund') THEN bank_id END,tx.reference);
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

REVOKE ALL ON webos_property.legacy_lease_deposit FROM PUBLIC;
REVOKE ALL ON FUNCTION webos_property.lease_deposit_position(bigint),webos_property.check_lease_deposit_position() FROM PUBLIC;
COMMIT;
