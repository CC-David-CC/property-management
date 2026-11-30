"""Exercise the normal Files write and read functions in an isolated Property QA clone."""
import copy
import hashlib
import json
import re
import secrets
import sys
import time
import uuid

import psycopg


def verify(database):
    if not re.fullmatch(r'webos_qa_property_bank_\d{2}', database):
        raise ValueError('Use a disposable Property bank rehearsal database')
    with psycopg.connect(dbname=database) as db:
        sql = db.execute
        owner, worker = sql('''SELECT c.owner_subject,r.actor FROM webos_property.completion c
            JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
            WHERE r.actor<>c.owner_subject LIMIT 1''').fetchone()
        tree, admission = sql('''SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t
            CROSS JOIN webos_files.admission_authority a''').fetchone()
        def login(subject):
            sql('RESET ROLE')
            sid = str(uuid.uuid4())
            x,y = (secrets.token_urlsafe(32) for _ in range(2))
            sql('''INSERT INTO webos_identity.registered_session(token_digest,sid,subject,account_generation,deadline,key_x,key_y)
                SELECT %s,%s,subject,generation,%s,%s,%s FROM webos_identity.account WHERE subject=%s''',
                (secrets.token_urlsafe(32),sid,int(time.time())+600,x,y,subject))
            sql('SET LOCAL ROLE webos_live_files')
            assert sql('SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user').fetchone()==(False,False)
            for key,value in zip(('subject','session','key_x','key_y','tree_epoch','admission_epoch'),
                                 (subject,sid,x,y,tree,admission),strict=True):
                sql('SELECT set_config(%s,%s,true)',('webos_files.'+key,value))
        name = 'Reconciliation checks '+str(uuid.uuid4())+'.propertymgmt'
        def save(doc, previous=None):
            body = json.dumps(doc).encode()
            expected = str(previous[0])+'.'+str(previous[1]) if previous else None
            return sql('SELECT * FROM webos_files.accept_file(%s,%s,%s,%s,%s)',
                       ([name], previous[2] if previous else None, body, hashlib.sha256(body).hexdigest(), expected)).fetchone()
        def read(row):
            return sql('SELECT webos_property.open_native(%s,%s,%s)',([name],row[0],row[1])).fetchone()[0]
        checks=[]
        def refuse(label,state,action):
            try:
                with db.transaction():
                    action()
            except psycopg.Error as error:
                assert error.sqlstate==state,(label,error.sqlstate,error)
            else:
                raise AssertionError(label)
            checks.append(label)
        def posting(key,day,one,two,amount):
            return {'id':key,'date':day,'kind':'journal','lines':[{'accountId':one,'amount':amount},{'accountId':two,'amount':-amount}]}
        def statement(key,day,account,amount,cleared):
            return {'id':key,'statementDate':day,'accountId':account,'statementBalance':amount,'status':'reconciled',
                    'reconciledOn':day,'clearedBalance':amount,'cleared':cleared}
        doc={'format':'property-management-backup','app':'property-management','version':1,'projectId':str(uuid.uuid4()),
             'settings':{'currency':'USD'},'collections':{
                'accounts':[{'id':key,'bank':bank} for key,bank in [('operating',True),('deposits',True),('rent',False)]],
                'transactions':[posting('rent-1','2027-06-01','operating','rent',120000),
                                posting('rent-2','2027-06-07','operating','rent',80000),
                                posting('transfer','2027-07-01','deposits','operating',50000)],
                'reconciliations':[statement('june','2027-06-30','operating',200000,['rent-2','rent-1']),
                                   statement('july','2027-07-31','operating',150000,['transfer']),
                                   statement('other-bank','2027-07-31','deposits',50000,['transfer'])]}}
        login(owner)
        saved=save(doc)
        assert json.loads(read(saved))==doc
        checks.append('two months and two bank accounts reconstruct in order, including both sides of one transfer')
        def altered(change):
            candidate=copy.deepcopy(doc)
            change(candidate['collections']['reconciliations'],candidate['collections']['transactions'])
            return save(candidate,saved)
        for label,change in [
            ('reject missing posting',lambda s,p:s[0]['cleared'].append('absent')),
            ('reject duplicate selection',lambda s,p:s[0]['cleared'].append('rent-2')),
            ('reject clearing a posting in two finished periods on one account',lambda s,p:s[1]['cleared'].append('rent-2')),
            ('reject posting after statement close',lambda s,p:p[0].update(date='2027-07-01')),
            ('reject voided or unrelated bank movement',lambda s,p:p[1].update(voided=True)),
            ('reject posting on a different bank account',lambda s,p:s[2]['cleared'].append('rent-2')),
            ('reject incorrect cumulative bank total',lambda s,p:s[1].update(statementBalance=-50000,clearedBalance=-50000)),
            ('reject fractional statement balance',lambda s,p:s[1].update(statementBalance=1.5)),
            ('reject inconsistent copied closing balance',lambda s,p:s[1].update(clearedBalance=42)),
            ('reject an open period before a later finished one',lambda s,p:s[0].update(status='open',reconciledOn=None)),
            ('reject a nonbank account',lambda s,p:s[2].update(accountId='rent')),
        ]:
            refuse(label,'22023',lambda:altered(change))
        assert json.loads(read(saved))==doc
        reopened=copy.deepcopy(doc)
        reopened['collections']['reconciliations'][1].update(status='open',reconciledOn=None,cleared=[])
        draft=save(reopened,saved)
        assert json.loads(read(draft))==reopened
        refuse('stale saved revision is rejected','WF409',lambda:save(doc,saved))
        finished=save(doc,draft)
        assert json.loads(read(finished))==doc
        checks.append('undo carries forward the former balance and permits an unfinished selection, then finish')
        checks.append('rejected writes preserve the accepted state')
        login(worker)
        assert read(finished) is None
        refuse('worker has no direct bank facts','42501',lambda:sql('TABLE webos_property.bank_reconciliation'))
        refuse('worker has no raw clearing rows','42501',lambda:sql('TABLE webos_property.reconciliation_selection'))
        checks.append('worker assignment does not confer owner Files access')
        sql('RESET ROLE')
        book, = sql('''SELECT b.book FROM webos_property.book b JOIN webos_property.native_revision n USING(snapshot)
            WHERE n.owner_subject=%s AND n.item=%s AND n.ordinal=%s''',(owner,finished[0],finished[1])).fetchone()
        assert sql("""SELECT count(*),count(*) FILTER (WHERE remainder->'cleared'='null'::jsonb)
            FROM webos_property.record WHERE book=%s AND collection='reconciliations'""",(book,)).fetchone()==(3,3)
        assert sql('SELECT count(*) FROM webos_property.reconciliation_selection WHERE book=%s',(book,)).fetchone()==(4,)
        checks.append('three statements and four ordered membership rows, with no lists duplicated in JSON')
        db.rollback()
    return checks


if __name__=='__main__':
    results=verify(sys.argv[1])
    print(json.dumps({'passed':len(results),'cases':results},indent=2))
