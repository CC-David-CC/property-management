BEGIN;
-- These are accepted lease transactions in one Property book. Keep source line
-- order and location identity, even for leases at different sites in the same business.
CREATE FUNCTION webos_property.rent_events(b bigint)
RETURNS TABLE(source_key text,kind text,day date,lease text,bank text,reference text,voided boolean,voided_at text,lines jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT p.id::text,p.kind,p.posting_date,r.remainder->>'leaseId',r.remainder->>'bankAccountId',
      nullif(btrim(r.remainder->>'ref'),''),coalesce((r.remainder->>'voided')::boolean,false),r.remainder->>'voidedAt',
      (SELECT jsonb_agg(jsonb_build_array(l.account,l.amount,l.remainder->>'propertyId',l.remainder->>'unitId',l.remainder->>'forAccountId')
          ORDER BY l.position) FROM webos_property.posting_line l WHERE (l.book,l.posting)=(p.book,p.id))
    FROM webos_property.posting p JOIN webos_property.record r USING(book,collection,id)
    JOIN webos_property.lease ls ON (ls.book,ls.id)=(p.book,r.remainder->>'leaseId')
    WHERE p.book=b AND p.kind IN ('charge','payment');
$$;

-- The manager supplies both actual Files revisions and a chart mapping. Existing
-- transactions (including ones removed in older editions) form the opening baseline.
CREATE FUNCTION webos_property.route_rent(team uuid,src text[],src_rev text,src_book text,dst text[],dst_rev text,dst_book text,
   mapping jsonb,bank_reference_domain text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.manager(team); source_project_id uuid; destination_id uuid; source_file record; dest_file record;
    src_row webos_property.book; dst_row webos_accounting.book; ch webos_accounting.route; native text;
BEGIN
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
    SELECT * INTO ch FROM webos_accounting.route WHERE (business,source_project,source_book)=(team,source_project_id,src_book);
    IF FOUND THEN
        IF (ch.destination,ch.destination_book,ch.reference_domain) IS DISTINCT FROM (destination_id,dst_book,bank_reference_domain)
            OR mapping IS DISTINCT FROM (SELECT jsonb_object_agg(source_account,target_account) FROM webos_accounting.account_mapping WHERE route=ch.route)
        THEN RAISE EXCEPTION 'Existing posting route differs' USING ERRCODE='WF409'; END IF;
        RETURN ch.route;
    END IF;
    INSERT INTO webos_accounting.route(business,source_project,source_book,destination,destination_book,starting_ordinal,reference_domain)
      VALUES(team,source_project_id,src_book,destination_id,dst_book,source_file.ordinal,bank_reference_domain) RETURNING * INTO ch;
    INSERT INTO webos_accounting.account_mapping SELECT ch.route,m.key,m.value FROM jsonb_each_text(mapping) m;
    INSERT INTO webos_accounting.source_decision(route,source_key,signature,canonical)
      SELECT DISTINCT ch.route,t.source_key,'opening',NULL::uuid FROM webos_property.native_revision n JOIN webos_property.book b USING(snapshot)
       CROSS JOIN LATERAL webos_property.rent_events(b.book) t WHERE (n.owner_subject,n.item,b.local_id)=(who,source_file.id,src_book);
    RETURN ch.route;
END;
$$;

CREATE FUNCTION webos_property.enqueue_rent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE ch webos_accounting.route; b webos_property.book; tx record; known webos_accounting.source_decision;
    sign text; mapped jsonb; original webos_accounting.event; queued uuid; bank_id text; authorized boolean:=false;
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
            CROSS JOIN LATERAL webos_property.rent_events(previous.book) gone
            JOIN webos_accounting.source_decision known_tx ON (known_tx.route,known_tx.source_key)=(ch.route,gone.source_key)
            WHERE (n.owner_subject,n.item,n.ordinal,previous.local_id)=(NEW.subject,NEW.id,NEW.ordinal-1,ch.source_book)
              AND known_tx.canonical IS NOT NULL AND NOT EXISTS (SELECT FROM webos_property.rent_events(b.book) present
                  WHERE present.source_key=gone.source_key))
            AND NOT EXISTS (SELECT FROM webos_files.revision prior WHERE (prior.subject,prior.id,prior.digest)=(NEW.subject,NEW.id,NEW.digest)
                AND prior.ordinal<NEW.ordinal)
        THEN RAISE EXCEPTION 'Removed rent posting requires a linked correction' USING ERRCODE='WF409'; END IF;
        FOR tx IN SELECT * FROM webos_property.rent_events(b.book) ORDER BY source_key LOOP
            sign:=encode(sha256(convert_to(jsonb_build_array(tx.kind,tx.day,b.currency,tx.lease,tx.bank,tx.reference,tx.lines)::text,'UTF8')),'hex');
            SELECT * INTO known FROM webos_accounting.source_decision d WHERE (d.route,d.source_key)=(ch.route,tx.source_key);
            IF FOUND THEN
                IF known.canonical IS NULL THEN CONTINUE; END IF;
                IF known.signature<>sign THEN RAISE EXCEPTION 'Routed posting requires a linked correction' USING ERRCODE='WF409'; END IF;
                IF NOT tx.voided THEN CONTINUE; END IF;
                SELECT * INTO STRICT original FROM webos_accounting.event WHERE event=known.canonical;
                IF EXISTS(SELECT FROM webos_accounting.event WHERE reverses=original.event) THEN CONTINUE; END IF;
                IF original.route<>ch.route OR original.source_key<>tx.source_key THEN
                   RAISE EXCEPTION 'Reverse the original business receipt' USING ERRCODE='WF409'; END IF;
                IF tx.voided_at IS NULL OR left(tx.voided_at,10)::date<tx.day THEN
                   RAISE EXCEPTION 'A dated reversal is required' USING ERRCODE='22023'; END IF;
                IF NOT authorized THEN PERFORM webos_teams.manager(ch.business); authorized:=true; END IF;
                SELECT jsonb_agg(jsonb_build_array(l.account,-l.amount,l.memo) ORDER BY l.position) INTO mapped
                  FROM webos_accounting.event_line l WHERE l.event=original.event;
                PERFORM webos_accounting.emit(ch,tx.source_key,NEW.ordinal,'reverse',left(tx.voided_at,10)::date,original.currency,
                   'Reversal of '||original.memo,mapped,NULL,NULL,original.event);
                CONTINUE;
            END IF;
            IF NOT authorized THEN PERFORM webos_teams.manager(ch.business); authorized:=true; END IF;
            queued:=NULL;
            IF NOT tx.voided THEN
                SELECT jsonb_agg(jsonb_build_array(m.target_account,(l.v->>1)::bigint,
                      concat_ws(' / ',tx.lease,l.v->>2,l.v->>3)) ORDER BY l.n) INTO mapped
                  FROM jsonb_array_elements(tx.lines) WITH ORDINALITY l(v,n)
                  LEFT JOIN webos_accounting.account_mapping m ON (m.route,m.source_account)=(ch.route,l.v->>0);
                IF EXISTS (SELECT FROM jsonb_array_elements(mapped) l WHERE l->>0 IS NULL) THEN
                    RAISE EXCEPTION 'Missing destination account for a lease posting' USING ERRCODE='22023'; END IF;
                SELECT m.target_account INTO bank_id FROM webos_accounting.account_mapping m WHERE (m.route,m.source_account)=(ch.route,tx.bank);
                queued:=webos_accounting.emit(ch,tx.source_key,NEW.ordinal,tx.kind,tx.day,coalesce(b.currency,'USD'),
                     concat_ws(' ',CASE tx.kind WHEN 'charge' THEN 'Lease charge' ELSE 'Lease receipt' END,tx.lease,tx.reference),
                     mapped,CASE WHEN tx.kind='payment' THEN bank_id END,tx.reference);
            END IF;
            INSERT INTO webos_accounting.source_decision VALUES(ch.route,tx.source_key,sign,queued);
        END LOOP;
    END LOOP;
    RETURN NEW;
END;
$$;
-- Trigger order places capture after property_native_revision. Both changes share the Files transaction.
CREATE TRIGGER property_rent_events AFTER INSERT ON webos_files.revision FOR EACH ROW EXECUTE FUNCTION webos_property.enqueue_rent();
REVOKE ALL ON FUNCTION webos_property.rent_events(bigint),webos_property.route_rent(uuid,text[],text,text,text[],text,text,jsonb,text),
   webos_property.enqueue_rent() FROM PUBLIC;
COMMIT;
