BEGIN;
SELECT pg_advisory_xact_lock(4831,0);

-- A reconciliation is the business's comparison with a bank-issued statement.
-- The statement amount is transcribed once. The optional wire clearedBalance
-- repeats that amount after finishing and may persist when the user reopens it.
CREATE TABLE webos_property.bank_reconciliation (
    book bigint, id webos_property.local_key,
    account webos_property.local_key NOT NULL, statement_day date NOT NULL,
    statement_balance webos_property.minor_units NOT NULL,
    status text NOT NULL CHECK (status IN ('open','reconciled')), finished_on date,
    collection text GENERATED ALWAYS AS ('reconciliations') STORED,
    account_collection text GENERATED ALWAYS AS ('accounts') STORED,
    PRIMARY KEY (book,id), UNIQUE (book,account,statement_day),
    FOREIGN KEY (book,collection,id) REFERENCES webos_property.record,
    FOREIGN KEY (book,account_collection,account) REFERENCES webos_property.record,
    CHECK (status='reconciled' OR finished_on IS NULL)
);
CREATE UNIQUE INDEX one_open_reconciliation ON webos_property.bank_reconciliation (book,account) WHERE status='open';
CREATE TABLE webos_property.reconciliation_selection (
    book bigint, reconciliation webos_property.local_key, posting webos_property.local_key,
    position integer NOT NULL CHECK (position>0),
    PRIMARY KEY (book,reconciliation,posting), UNIQUE (book,reconciliation,position),
    FOREIGN KEY (book,reconciliation) REFERENCES webos_property.bank_reconciliation,
    FOREIGN KEY (book,posting) REFERENCES webos_property.posting
);
ALTER TABLE webos_property.bank_reconciliation ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_property.reconciliation_selection ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION webos_property.import_reconciliations(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM webos_property.record WHERE book=b AND collection='reconciliations') THEN RETURN; END IF;
    INSERT INTO webos_property.bank_reconciliation(book,id,account,statement_day,statement_balance,status,finished_on)
        SELECT b,id,remainder->>'accountId',webos_property.iso_day(remainder->'statementDate'),
               (remainder->>'statementBalance')::numeric,remainder->>'status',webos_property.iso_day(remainder->'reconciledOn')
          FROM webos_property.record WHERE book=b AND collection='reconciliations';
    IF EXISTS (SELECT FROM webos_property.bank_reconciliation s
        JOIN webos_property.record a ON (a.book,a.collection,a.id)=(s.book,'accounts',s.account)
        JOIN webos_property.record r ON (r.book,r.collection,r.id)=(s.book,'reconciliations',s.id)
        WHERE s.book=b AND (a.remainder->'bank' IS DISTINCT FROM 'true'::jsonb
          OR (r.remainder->>'clearedBalance' IS NOT NULL AND r.remainder->'clearedBalance'<>to_jsonb(s.statement_balance))
          OR (s.status='open' AND EXISTS (SELECT FROM webos_property.bank_reconciliation newer
             WHERE (newer.book,newer.account)=(s.book,s.account) AND newer.statement_day>s.statement_day)))) THEN
        RAISE EXCEPTION 'Invalid bank account, closing balance or open statement date' USING ERRCODE='22023';
    END IF;
    INSERT INTO webos_property.reconciliation_selection
        SELECT b,r.id,x.value#>>'{}',x.n FROM webos_property.record r
          CROSS JOIN LATERAL jsonb_array_elements(r.remainder->'cleared') WITH ORDINALITY x(value,n)
         WHERE r.book=b AND r.collection='reconciliations';

    -- Only a finished match is authoritative. Draft selections are editable
    -- and the app can filter a subsequently voided posting when resumed.
    IF EXISTS (SELECT FROM webos_property.reconciliation_selection x
        JOIN webos_property.bank_reconciliation s ON (s.book,s.id)=(x.book,x.reconciliation)
        WHERE x.book=b AND s.status='reconciled' GROUP BY s.account,x.posting HAVING count(*)>1) THEN
        RAISE EXCEPTION 'Posting cleared twice on the same bank account' USING ERRCODE='22023';
    END IF;
    IF EXISTS (
        WITH movements AS (
            SELECT s.id,s.account,s.statement_day,s.statement_balance,
                   (p.posting_date<=s.statement_day AND NOT coalesce((r.remainder->>'voided')::boolean,false)
                    AND effect.amount IS NOT NULL AND effect.amount<>0) AS eligible,effect.amount,x.posting
              FROM webos_property.bank_reconciliation s
              LEFT JOIN webos_property.reconciliation_selection x ON (x.book,x.reconciliation)=(s.book,s.id)
              LEFT JOIN webos_property.posting p ON (p.book,p.id)=(x.book,x.posting)
              LEFT JOIN webos_property.record r ON (r.book,r.collection,r.id)=(p.book,p.collection,p.id)
              LEFT JOIN LATERAL (SELECT sum(l.amount) amount FROM webos_property.posting_line l
                                  WHERE (l.book,l.posting,l.account)=(s.book,x.posting,s.account)) effect ON true
             WHERE s.book=b AND s.status='reconciled'
        ), closing AS (
            SELECT account,statement_day,statement_balance,
                   bool_and(eligible) FILTER (WHERE posting IS NOT NULL) AS valid,
                   sum(coalesce(sum(amount),0)) OVER (PARTITION BY account ORDER BY statement_day) AS cleared
              FROM movements GROUP BY account,statement_day,statement_balance
        ) SELECT FROM closing WHERE valid IS FALSE OR statement_balance<>cleared) THEN
        RAISE EXCEPTION 'Finished reconciliation differs from its cleared bank movements' USING ERRCODE='22023';
    END IF;
    UPDATE webos_property.record SET remainder=
        webos_property.mask(remainder,ARRAY['accountId','statementDate','statementBalance','reconciledOn','status','cleared','clearedBalance'])
        || CASE WHEN remainder->>'clearedBalance' IS NOT NULL THEN '{"clearedBalance":true}'::jsonb ELSE '{}'::jsonb END
      WHERE book=b AND collection='reconciliations';
END;
$$;
REVOKE ALL ON FUNCTION webos_property.import_reconciliations(bigint) FROM PUBLIC;

ALTER VIEW webos_property.record_export RENAME TO record_export_base;
CREATE VIEW webos_property.record_export AS
SELECT book,collection,position,value FROM webos_property.record_export_base WHERE collection<>'reconciliations'
UNION ALL
SELECT r.book,r.collection,r.position,webos_property.restore_fields(r.value,jsonb_build_object(
       'accountId',s.account,'statementDate',to_char(s.statement_day,'YYYY-MM-DD'),'statementBalance',s.statement_balance,
       'reconciledOn',to_char(s.finished_on,'YYYY-MM-DD'),'status',s.status,
       'clearedBalance',CASE WHEN r.value->'clearedBalance'='true'::jsonb THEN s.statement_balance END,
       'cleared',coalesce((SELECT jsonb_agg(x.posting ORDER BY x.position)
                            FROM webos_property.reconciliation_selection x WHERE (x.book,x.reconciliation)=(s.book,s.id)),'[]')))
  FROM webos_property.record_export_base r JOIN webos_property.bank_reconciliation s
    ON s.book=r.book AND s.id=r.value->>'id' WHERE r.collection='reconciliations';

ALTER FUNCTION webos_property.import_book(bigint,text,integer,jsonb,jsonb,jsonb) RENAME TO import_book_records;
CREATE FUNCTION webos_property.import_book(snap bigint,local_book text,pos integer,wrapper jsonb,doc jsonb,files jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE b bigint;
BEGIN
    PERFORM webos_property.import_book_records(snap,local_book,pos,wrapper,doc,files);
    SELECT book INTO STRICT b FROM webos_property.book WHERE snapshot=snap AND local_id=local_book;
    PERFORM webos_property.import_reconciliations(b);
END;
$$;
REVOKE ALL ON FUNCTION webos_property.import_book(bigint,text,integer,jsonb,jsonb,jsonb) FROM PUBLIC;
DO $$
DECLARE b bigint;
BEGIN
    FOR b IN SELECT DISTINCT book FROM webos_property.record WHERE collection='reconciliations' LOOP
        PERFORM webos_property.import_reconciliations(b);
    END LOOP;
    IF EXISTS (SELECT FROM webos_property.native_revision n
        JOIN webos_files.revision v ON (v.subject,v.id,v.ordinal)=(n.owner_subject,n.item,n.ordinal)
        JOIN webos_files.content c USING(digest)
        WHERE EXISTS (SELECT FROM webos_property.book k JOIN webos_property.bank_reconciliation s USING(book) WHERE k.snapshot=n.snapshot)
          AND webos_property.export_snapshot(n.snapshot) IS DISTINCT FROM convert_from(c.bytes,'UTF8')::jsonb) THEN
        RAISE EXCEPTION 'Historical bank reconciliation failed to reconstruct';
    END IF;
END;
$$;
COMMIT;
