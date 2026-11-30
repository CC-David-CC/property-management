"""Exercise the normal Files write and read functions in an isolated vendor-payments QA clone."""
import copy
import hashlib
import json
import re
import secrets
import sys
import time
import uuid

import psycopg


def verify(database, opening):
    if not re.fullmatch(r'webos_qa_property_bills_\d{2}', database):
        raise ValueError('Use a disposable Property payables rehearsal database')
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
        name = 'Vendor settlement checks '+str(uuid.uuid4())+'.propertymgmt'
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
        def payment(key,vendor,shares):
            allocations=[]
            lines=[]
            for bill,locations in shares:
                allocations.append({'billId':bill,'amount':sum(amount for site,amount in locations)})
                for site,amount in locations:
                    lines.extend([{'accountId':'acc-ap','vendorId':vendor,'billId':bill,'propertyId':site,'amount':amount},
                                  {'accountId':'quay-bank','vendorId':vendor,'propertyId':site,'amount':-amount}])
            return {'id':key,'vendorId':vendor,'kind':'bill-payment','date':'2027-03-08','bankAccountId':'quay-bank',
                    'allocations':allocations,'lines':lines}
        doc=copy.deepcopy(opening)
        movements=doc['collections']['tx.2027-03']
        movements.append(payment('first','wiring',[('safety',[('north-yard',1),('west-yard',1)]),('lighting',[('north-yard',3000)])]))
        movements.append(payment('next','wiring',[('lighting',[('north-yard',4200)]),('safety',[
            ('north-yard',10000),('south-yard',10001),('west-yard',10000),('east-yard',10001)])]))
        login(owner)
        with db.transaction(force_rollback=True):
            yen=copy.deepcopy(opening)
            yen['settings']['currency']='JPY'
            for bill in yen['collections']['tx.2027-03']:
                for line in bill['lines']:
                    line['amount']=(abs(line['amount'])//100)*100*(1 if line['amount']>=0 else -1)
            accepted=save(yen)
            invalid=copy.deepcopy(yen)
            invalid['collections']['tx.2027-03'].append(payment('fraction','wiring',[('safety',[('north-yard',50),('south-yard',50)])]))
            refuse('one yen split into two fractional-yen payable lines is rejected', '22023',lambda:save(invalid,accepted))
            assert json.loads(read(accepted))==yen
            yen['collections']['tx.2027-03'].append(payment('whole','wiring',[('safety',[('north-yard',100)])]))
            next_row=save(yen,accepted)
            assert next_row[1]==accepted[1]+1 and json.loads(read(next_row))==yen
            checks.append('whole-yen posting accepted and reopened after failed allocation without a skipped revision')
        saved=save(doc)
        assert json.loads(read(saved))==doc
        checks.append('two bills settled in two ordered payments over four locations; independent third-party bill stays open')
        def altered(change):
            other=copy.deepcopy(doc)
            rows=other['collections']['tx.2027-03']
            change(rows,rows[-2])
            return save(other,saved)
        def relocate(rows,payment):
            payment['lines'][0]['propertyId']='south-yard'
            payment['lines'][1]['propertyId']='south-yard'
        def other_bank(rows,payment):
            payment['lines'][1]['propertyId']='south-yard'
        def cross_vendor(rows,payment):
            rows[0]['vendorId']='porter'
            for line in rows[0]['lines']:line['vendorId']='porter'
        for label,change in [
            ('a nonexistent bill cannot receive a payment',lambda rows,p:p['allocations'][0].update(billId='other')),
            ('a payment cannot be its own bill',lambda rows,p:p['allocations'][0].update(billId=p['id'])),
            ('the same bill cannot appear twice on a remittance',lambda rows,p:p['allocations'].append(p['allocations'][0])),
            ('one penny cannot disappear from an allocation',lambda rows,p:p['allocations'][0].update(amount=1)),
            ('half a penny cannot enter an allocation',lambda rows,p:p['allocations'][0].update(amount=2.5)),
            ('an amount must be backed by applied lines',lambda rows,p:p['lines'][0].update(billId='lighting')),
            ('wrong payee rejected even if all money balances',cross_vendor),
            ('an active payment cannot settle a voided bill',lambda rows,p:rows[0].update(voided=True)),
            ('the bank and payable use the same rental location',other_bank),
            ('one location cannot pay above its own remaining debt',relocate),
            ('expense account is not a payment bank',lambda rows,p:p.update(bankAccountId='repairs-wren')),
            ('vendor listed on a posting line must match its remittance',lambda rows,p:p['lines'][0].update(vendorId='porter')),
        ]:
            refuse(label,'22023',lambda:altered(change))
        assert json.loads(read(saved))==doc
        voided=copy.deepcopy(doc)
        rows=voided['collections']['tx.2027-03']
        rows[-1]['voided']=True
        rows[-2]['voided']=True
        rows[0]['vendorId']='porter'
        for line in rows[0]['lines']:line['vendorId']='porter'
        amended=save(voided,saved)
        assert json.loads(read(amended))==voided
        checks.append('voided remittances retain the original payee after the bill vendor changes')
        refuse('stale settlement cannot replace a newer revision','WF409',lambda:save(doc,saved))
        login(worker)
        assert read(saved) is None
        for relation in ('bill_allocation','bill_allocation_line','bill_allocation_amount','vendor_payment','vendor_bill'):
            refuse('private '+relation+' access denied to the runtime role','42501',lambda:sql('TABLE webos_property.'+relation))
        sql('RESET ROLE')
        book,=sql('SELECT book FROM webos_property.native_revision JOIN webos_property.book USING(snapshot) WHERE item=%s AND ordinal=1',(saved[0],)).fetchone()
        facts=sql('SELECT payment,bill,amount FROM webos_property.bill_allocation_amount WHERE book=%s ORDER BY payment,position',(book,)).fetchall()
        assert facts==[('first','safety',2),('first','lighting',3000),('next','lighting',4200),('next','safety',40002)]
        assert sql("SELECT count(*) FROM webos_property.bill_allocation_line WHERE book=%s",(book,)).fetchone()==(8,)
        assert sql("""SELECT count(*) FROM webos_property.record WHERE book=%s AND jsonb_typeof(remainder->'allocations')='array'""",(book,)).fetchone()==(0,)
        checks.append('four allocations reconstruct from eight applied lines without a duplicate stored amount or JSON list')
        checks.append('worker is isolated and rejected saves preserve the accepted bytes')
        db.rollback()
    return checks

if __name__=='__main__':
    import os
    results=verify(sys.argv[1],json.loads(os.environ['PROPERTY_VENDOR_OPENING']))
    print(json.dumps({'passed':len(results),'cases':results},indent=2))
