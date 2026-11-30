"""Run in a transaction in a disposable copy of the synthetic landlord rehearsal."""
import base64
import copy
import hashlib
import json
import os
import secrets
import time
import uuid

import psycopg


def verify(database, opening):
    if not database.startswith('webos_qa_restore_'):
        raise ValueError('Expected a disposable WebOS rehearsal')
    checks = []
    with psycopg.connect(dbname=database) as db:
        # This fixture has real registered accounts, a bound Files tree and a
        # landlord and maintenance worker previously qualified through the UI.
        owner, worker = db.execute("""SELECT c.owner_subject,r.actor FROM webos_property.completion c
            JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal) LIMIT 1""").fetchone()
        epochs = db.execute('SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t CROSS JOIN webos_files.admission_authority a').fetchone()
        sessions = {}
        for subject in (owner, worker):
            sid = str(uuid.uuid4())
            x,y = secrets.token_urlsafe(32),secrets.token_urlsafe(32)
            db.execute("""INSERT INTO webos_identity.registered_session(token_digest,sid,subject,account_generation,deadline,key_x,key_y)
                SELECT %s,%s,subject,generation,%s,%s,%s FROM webos_identity.account WHERE subject=%s""",
                (secrets.token_urlsafe(32),sid,int(time.time())+600,x,y,subject))
            sessions[subject] = (subject,sid,x,y,*epochs)
        def act(subject):
            db.execute('RESET ROLE')
            db.execute('SET LOCAL ROLE webos_qa_files')
            for k,v in zip(('subject','session','key_x','key_y','tree_epoch','admission_epoch'),sessions[subject],strict=True):
                db.execute('SELECT set_config(%s,%s,true)',('webos_files.'+k,v))
        db.execute('SELECT webos_property.enable_native(%s)',(owner,))
        act(owner)
        name = 'Normalized lease fixture.propertymgmt'
        def save(doc, before=None, token=True):
            body = json.dumps(doc,ensure_ascii=True,indent=2).encode()
            args=([name], before[2] if before else None,body,hashlib.sha256(body).hexdigest())
            if token:
                expected=str(before[0])+'.'+str(before[1]) if before else None
                return db.execute('SELECT * FROM webos_files.accept_file(%s,%s,%s,%s,%s)',(*args,expected)).fetchone()
            return db.execute('SELECT * FROM webos_files.accept_file(%s,%s,%s,%s)',args).fetchone()
        def read(row,path=name):
            return db.execute('SELECT webos_property.open_native(%s,%s,%s)',([path],row[0],row[1])).fetchone()[0]
        def denied(label,action,state):
            try:
                with db.transaction(): action()
            except psycopg.Error as error:
                assert error.sqlstate==state,(label,error.sqlstate,str(error))
            else:
                raise AssertionError(label)
            checks.append(label)
        doc=copy.deepcopy(opening)
        leases=doc['collections']['leases']
        tenants=doc['collections']['tenants']
        leases[0]['tenantIds']=[tenants[2]['id'],tenants[0]['id']]
        tenants[0]['emails']=['repairs@example.invalid','lease@example.invalid']
        tenants[0]['phones']=['0100','0200','0300']
        second_owner={**doc['collections']['owners'][0],'id':'coowner'}
        doc['collections']['owners'].append(second_owner)
        doc['collections']['properties'][0]['owners']=[{'ownerId':'mara-vale','pct':62.5},{'ownerId':'coowner','pct':37.5}]
        units=doc['collections']['units']
        units.extend([{**units[0],'id':key,'name':key} for key in ('suite-b','bay-c')])
        leases[0]['additionalUnitIds']=['bay-c','suite-b']
        leases[0]['guarantees']=[{'partyId':tenants[1]['id'],'unitId':'suite-b'}]
        original_bytes=base64.b64decode(os.environ['WEBOS_NATIVE_TEST_PDF'],validate=True)
        assert original_bytes.startswith(b'%PDF-')
        doc['files']={'lease-evidence.pdf':base64.b64encode(original_bytes).decode()}
        leases[0]['attachments']=[{'id':'pdf','name':'example.pdf','path':'lease-evidence.pdf','size':len(original_bytes),'type':'application/pdf'}]
        doc['collections']['tx.2027-06']=[{'id':'rent-receipt','date':'2027-06-05','kind':'receipt',
            'lines':[{'accountId':'acc-operating','amount':60000},{'accountId':'acc-ar','amount':-60000}]}]
        stored=save(doc)
        assert json.loads(read(stored))==doc
        checks.append('full native document rebuilt with ordered tenants, amounts and PDF bytes')
        act(worker)
        assert read(stored) is None
        denied('runtime has no raw project tables',lambda:db.execute('SELECT * FROM webos_property.lease'),'42501')
        act(owner)
        denied('wrong owner path refused',lambda:read(stored,'Absent.propertymgmt'),'WF404')
        denied('digest-only replacement refused even for identical bytes',lambda:save(doc,stored,False),'WF409')
        for label,change in [
            ('unit in another property',lambda d:d['collections']['leases'][0].update(propertyId='other')),
            ('same space twice',lambda d:d['collections']['leases'][0].update(additionalUnitIds=['suite-b','suite-b'])),
            ('primary appears again',lambda d:d['collections']['leases'][0].update(additionalUnitIds=[units[0]['id']])),
            ('unknown covered unit',lambda d:d['collections']['leases'][0].update(additionalUnitIds=['no-suite'])),
            ('overlapping lease on additional space',lambda d:d['collections']['leases'][1].update(additionalUnitIds=['suite-b'])),
            ('guarantee exceeds covered spaces',lambda d:d['collections']['leases'][0]['guarantees'][0].update(unitId=units[1]['id'])),
            ('guarantee missing party',lambda d:d['collections']['leases'][0]['guarantees'][0].update(partyId='absent')),
            ('duplicate guarantee',lambda d:d['collections']['leases'][0]['guarantees'].__imul__(2)),
            ('unknown guarantee field',lambda d:d['collections']['leases'][0]['guarantees'][0].update(assumed=True)),
            ('wrong scope shape',lambda d:d['collections']['leases'][0].update(additionalUnitIds=None)),
            ('unknown tenant',lambda d:d['collections']['leases'][0].update(tenantIds=['missing'])),
            ('repeated tenant',lambda d:d['collections']['leases'][0].update(tenantIds=['tenant-01','tenant-01'])),
            ('invalid calendar date',lambda d:d['collections']['leases'][0].update(start='2027-02-30')),
            ('fractional minor units',lambda d:d['collections']['leases'][0]['recurring'][0].update(amount=1.5)),
            ('missing account',lambda d:d['collections']['leases'][0]['recurring'][0].update(accountId='missing')),
            ('unknown book currency',lambda d:d['settings'].update(currency='ZZZ')),
            ('incorrect attachment length',lambda d:d['collections']['leases'][0]['attachments'][0].update(size=1)),
            ('unreferenced attachment',lambda d:d['files'].update(extra='YQ==')),
            ('unbalanced posting',lambda d:d['collections']['tx.2027-06'][0]['lines'][0].update(amount=1)),
            ('wrong transaction month',lambda d:d['collections']['tx.2027-06'][0].update(date='2027-07-05')),
            ('wrong app',lambda d:d.update(app='contracts'))]:
            bad=copy.deepcopy(doc)
            change(bad)
            denied(label,lambda:save(bad,stored),'22023')
        assert json.loads(read(stored))==doc
        checks.append('all rejected changes preserved accepted project and revision')
        updated=copy.deepcopy(doc)
        updated['collections']['leases'][0]['recurring'][0]['amount']+=1
        newer=save(updated,stored)
        returned=save(doc,newer)
        denied('stale accepted revision after bytes return',lambda:save(updated,stored),'WF409')
        denied('digest-only delete refused',lambda:db.execute('SELECT webos_files.change_location(%s,%s,NULL)',([name],returned[2])),'WF409')
        renamed='Moved lease fixture.data'
        db.execute('SELECT webos_files.change_location(%s,%s,%s,%s)',([name],returned[2],[renamed],f'{returned[0]}.{returned[1]}'))
        assert json.loads(read(returned,renamed))==doc
        checks.append('tracked item survives rename to a different extension')
        db.execute('RESET ROLE')
        snap,book=db.execute("""SELECT n.snapshot,b.book FROM webos_property.native_revision n JOIN webos_property.book b USING(snapshot)
          WHERE (n.owner_subject,n.item,n.ordinal)=(%s,%s,%s)""",(owner,returned[0],returned[1])).fetchone()
        scope=(book,leases[0]['id'])
        assert db.execute('SELECT unit FROM webos_property.lease_space WHERE book=%s AND lease=%s ORDER BY position',scope).fetchall()==[(units[0]['id'],),('bay-c',),('suite-b',)]
        assert db.execute('SELECT party,unit FROM webos_property.lease_guarantee WHERE book=%s AND lease=%s',scope).fetchall()==[(tenants[1]['id'],'suite-b')]
        checks.append('three covered units, two occupants, one explicitly scoped nonresident guarantor')
        assert db.execute('SELECT tenant FROM webos_property.lease_tenant WHERE book=%s AND lease=%s ORDER BY position',(book,leases[0]['id'])).fetchall()==[(tenants[2]['id'],),(tenants[0]['id'],)]
        assert db.execute('SELECT sum(amount),count(*) FROM webos_property.posting_line WHERE book=%s',(book,)).fetchone()==(0,2)
        assert db.execute('SELECT channel,count(*) FROM webos_property.contact WHERE book=%s AND id=%s GROUP BY channel ORDER BY channel',
                          (book,tenants[0]['id'])).fetchall()==[('emails',2),('phones',3)]
        assert db.execute('SELECT sum(percent),count(*) FROM webos_property.ownership WHERE book=%s AND property=%s',
                          (book,doc['collections']['properties'][0]['id'])).fetchone()==(100,2)
        checks+=['independent ordered tenancy and balanced posting rows','two owners, two emails and three phones without invented pairs']
        db.execute('UPDATE webos_property.recurring_charge SET amount=amount+42 WHERE book=%s AND lease=%s',(book,leases[0]['id']))
        act(owner)
        altered=json.loads(read(returned,renamed))
        assert altered['collections']['leases'][0]['recurring'][0]['amount']==leases[0]['recurring'][0]['amount']+42
        checks.append('Open uses normalized rent fact independently of archived input bytes')
        db.execute('RESET ROLE')
        portfolio=copy.deepcopy(opening)
        book_data={k:v for k,v in portfolio.items() if k not in ('files','app','projectId')}
        portfolio={'format':'property-management-portfolio','app':'property-management','version':1,'projectId':str(uuid.uuid4()),
            'books':[{'id':k,'name':k,'backup':copy.deepcopy(book_data)} for k in ('uk','jp')],'activeBookId':'jp','files':{}}
        for b,c in zip(portfolio['books'],('GBP','JPY'),strict=True): b['backup']['settings']['currency']=c
        act(owner)
        multi=save(portfolio)
        assert json.loads(read(multi))==portfolio
        bad=copy.deepcopy(portfolio)
        bad['books'][1]['backup']['collections']['tenants'].pop(0)
        denied('other book cannot supply a missing tenant',lambda:save(bad,multi),'22023')
        checks.append('two native books with colliding identities reconstruct independently')
        db.rollback()
    return checks


if __name__=='__main__':
    checks=verify(os.environ['WEBOS_NATIVE_TEST_DB'],json.loads(os.environ['WEBOS_NATIVE_TEST_DOCUMENT']))
    print(json.dumps({'passed':len(checks),'checks':checks},indent=2))
