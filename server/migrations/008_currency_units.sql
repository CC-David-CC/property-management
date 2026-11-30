BEGIN;
SELECT pg_advisory_xact_lock(4831,0);

-- Native files encode money in hundredths of the major unit. ISO 4217 List One
-- (2026-09-17) gives these currencies a zero exponent. A whole yen is stored as 100.
CREATE FUNCTION webos_property.check_currency_units(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE code text;
BEGIN
    SELECT currency INTO STRICT code FROM webos_property.book WHERE book=b;
    IF code IS NULL OR code NOT IN ('BIF','CLP','DJF','GNF','ISK','JPY','KMF','KRW','PYG','RWF','UGX','UYI','VND','VUV','XAF','XOF','XPF') THEN
        RETURN;
    END IF;
    IF EXISTS(SELECT FROM webos_property.posting_line WHERE book=b AND amount % 100 <> 0)
    OR EXISTS(SELECT FROM webos_property.recurring_charge WHERE book=b AND amount % 100 <> 0)
    OR EXISTS(SELECT FROM webos_property.lease WHERE book=b AND deposit % 100 <> 0)
    OR EXISTS(SELECT FROM webos_property.bank_reconciliation WHERE book=b AND statement_balance % 100 <> 0)
    THEN RAISE EXCEPTION 'Book contains a fractional unit of %',code USING ERRCODE='22023'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.check_currency_units(bigint) FROM PUBLIC;

CREATE OR REPLACE FUNCTION webos_property.import_book(snap bigint,local_book text,pos integer,wrapper jsonb,doc jsonb,files jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE b bigint;
BEGIN
    PERFORM webos_property.import_book_records(snap,local_book,pos,wrapper,doc,files);
    SELECT book INTO STRICT b FROM webos_property.book WHERE snapshot=snap AND local_id=local_book;
    PERFORM webos_property.import_vendor_payments(b);
    PERFORM webos_property.import_reconciliations(b);
    PERFORM webos_property.check_currency_units(b);
END;
$$;
DO $$
DECLARE b bigint;
BEGIN
    FOR b IN SELECT book FROM webos_property.book LOOP
        PERFORM webos_property.check_currency_units(b);
    END LOOP;
END;
$$;
COMMIT;
