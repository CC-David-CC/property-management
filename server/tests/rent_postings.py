"""Run in a disposable database as its administrator. Product operations use the Files role."""
from collections import Counter
from contextlib import contextmanager
from copy import deepcopy
import hashlib
import json
import re
import secrets
import time
import uuid

import psycopg


def rehearse(database, opening, oracle, *, vendors=False, catalog=False, catalog_destination=False):
    allowed = re.fullmatch(r'webos_qa_(rent_accounting|vendor_books)_[0-9]{2}', database)
    if not (allowed or (catalog and re.fullmatch(r'webos_qa_property_generated[0-9]{2}', database))
                    or (catalog_destination and re.fullmatch(r'webos_qa_accounting_catalog[0-9]{2}', database))):
        raise ValueError('Expected a private rent posting rehearsal database')
    db = psycopg.connect(dbname=database, autocommit=True)
    sql = db.execute
    first = lambda command, args=(): sql(command, args).fetchone()[0]
    check = []
    team = uuid.uuid4()
    label = 'Vale QA ' + str(team)[:8]
    source = uuid.uuid4() if catalog else label + '.propertymgmt'
    target = uuid.uuid4() if catalog_destination else label + '.accountingbook'
    rows = sql('''SELECT r.subject,r.ordinal,c.bytes FROM webos_files.revision r JOIN webos_files.content c USING(digest)
                  WHERE r.id=%s ORDER BY r.ordinal''', (oracle['sourceFile'],)).fetchall()
    assert [int(r[1]) for r in rows] == list(range(1,33))
    owner = rows[0][0]
    other = first(
        '''SELECT e.subject FROM webos_teams.enrolled e JOIN webos_identity.account a USING(subject)
           WHERE e.subject<>%s AND NOT a.disabled ORDER BY e.subject LIMIT 1''', (owner,))
    tree, admission = sql('SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t CROSS JOIN webos_files.admission_authority a').fetchone()

    def login(subject):
        sid = str(uuid.uuid4())
        x,y = secrets.token_urlsafe(32),secrets.token_urlsafe(32)
        sql('''INSERT INTO webos_identity.registered_session(token_digest,sid,subject,account_generation,deadline,key_x,key_y)
            SELECT %s,%s,subject,generation,%s,%s,%s FROM webos_identity.account WHERE subject=%s''',
            (secrets.token_urlsafe(32),sid,int(time.time())+900,x,y,subject))
        return subject,sid,x,y,tree,admission

    @contextmanager
    def actor(session, *, rollback=False):
        with db.transaction(force_rollback=rollback):
            sql('SET LOCAL ROLE webos_live_files')
            assert sql('SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user').fetchone() == (False,False)
            for key,value in zip(('subject','session','key_x','key_y','tree_epoch','admission_epoch'),session,strict=True):
                sql('SELECT set_config(%s,%s,true)',('webos_files.'+key,value))
            yield

    def revision(row):
        return str(row[0])+'.'+str(row[1])

    def save(name, body, old=None):
        if not isinstance(body,bytes):
            body=json.dumps(body,ensure_ascii=False).encode()
        if catalog_destination and name == target:
            item, _, accepted, digest, size = sql('SELECT * FROM webos_accounting.save_project(%s,%s,%s,%s)',
                (name,label,revision(old) if old else None,body)).fetchone()
            return item,int(accepted.rsplit('.',1)[1]),digest,size
        if isinstance(name,uuid.UUID):
            item, _, accepted, digest, _ = sql('SELECT * FROM webos_property.save_project(%s,%s,%s,%s)',
                (name,label+' '+str(name)[:8],revision(old) if old else None,body)).fetchone()
            return item,int(accepted.rsplit('.',1)[1]),digest
        return sql('SELECT * FROM webos_files.accept_file(%s,%s,%s,%s,%s)',
                   ([name],old[2] if old else None,body,hashlib.sha256(body).hexdigest(),revision(old) if old else None)).fetchone()

    def read_target():
        if catalog_destination:
            item, _, accepted, digest, size, body = sql('SELECT * FROM webos_accounting.open_project(%s,NULL)',(target,)).fetchone()
            assert hashlib.sha256(body).hexdigest()==digest
            return (item,int(accepted.rsplit('.',1)[1]),digest,size),json.loads(body)
        row=sql('SELECT * FROM webos_files.file_info(%s)',([target],)).fetchone()
        actual=json.loads(first('SELECT webos_accounting.open_native(%s,%s,%s)',([target],row[0],row[1])))
        return row,actual

    def refused(reason, code, action):
        try:
            with db.transaction():
                action()
        except psycopg.Error as exc:
            assert exc.sqlstate==code,(reason,exc.sqlstate,str(exc))
        else:
            raise AssertionError(reason)
        check.append(reason)

    sql("INSERT INTO webos_files.app_preview VALUES ('property-management',%s),('accounting',%s) ON CONFLICT DO NOTHING",(owner,owner))
    session, outsider = login(owner), login(other)
    desired = deepcopy(opening)
    book = {'profile':{'id':'vale','name':'Vale Homes','timeZone':'UTC'},
            'document':{'backup':deepcopy(opening['backup']),'files':{}}}
    backup = book['document']['backup']
    backup['settings']['company']['name']='Vale Homes'
    backup['collections']['txns']=[]
    desired['books']=[book]
    chart={r['name']:r['id'] for r in backup['collections']['accounts']}
    mapping={'acc-operating':chart['Checking'],'acc-ar':chart['Accounts Receivable'],'acc-rent':chart['Sales']}

    def route_for(name,src,dst,family='rent',accounts=mapping):
        if catalog_destination:
            return first('SELECT webos_property.configure_catalog_destination(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',
                (family,team,None if catalog else [name],name if catalog else None,revision(src),'main',target,
                    revision(dst),'vale',json.dumps(accounts),'QA statement'))
        params=(team,name if catalog else [name],revision(src),'main',[target],revision(dst),'vale',
                json.dumps(accounts),'QA statement')
        if catalog:
            return first('SELECT webos_property.configure_app_postings(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',(family,*params))
        if family=='rent':
            return first('SELECT webos_property.route_rent(%s,%s,%s,%s,%s,%s,%s,%s,%s)',params)
        return first('SELECT webos_property.configure_postings(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',(family,*params))

    def posting_status(name,family):
        query = ('SELECT posted,pending FROM webos_property.app_posting_status(%s,%s,%s)' if catalog else
                 'SELECT posted,pending FROM webos_accounting.posting_status(%s,%s,%s)')
        return sql(query,(team,name if catalog else [name],family)).fetchall()

    with actor(session):
        first('SELECT webos_teams.create_business(%s,%s)',(team,label))
        src=save(source,bytes(rows[0][2]))
        dst=save(target,desired)
        route=route_for(source,src,dst)
        assert read_target()[1]==desired
        assert posting_status(source,'rent')==[(0,0)]
        if catalog:
            assert route_for(source,src,dst)==route
            refused('stale catalog route binding preserves the existing route','WF409',
                    lambda:route_for(source,(src[0],src[1]+1,src[2]),dst))
        if catalog_destination:
            refused('stale Accounting catalog destination cannot replace the route','WF409',
                    lambda:route_for(source,src,(dst[0],dst[1]+1,dst[2])))
    if catalog_destination:
        sql("INSERT INTO webos_files.app_preview VALUES ('accounting',%s) ON CONFLICT DO NOTHING",(other,))
        with actor(outsider):
            refused('unrelated enrolled account cannot open the Accounting catalog destination','WF404',read_target)
    if catalog:
        with actor(outsider):
            refused('unrelated actor cannot inspect catalog posting status','42501',
                    lambda:posting_status(source,'rent'))
    if vendors:
        vendor_checks(db, actor, session, outsider, team, label, rows, src, dst, source, target,
                      save, read_target, refused, chart, check, route_for, posting_status)
        db.close()
        return
    count=lambda table: first('SELECT count(*) FROM webos_accounting.'+table+' e JOIN webos_accounting.route r USING(route) WHERE r.business=%s',(team,))
    assert count('event')==0
    with actor(session,rollback=True):
        save(source,bytes(rows[1][2]),src)
    assert count('event')==0
    check.append('source decision and outbox roll back together')
    for _,ordinal,body in rows[1:]:
        with actor(session):
            src=save(source,bytes(body),src)
            assert src[1]==ordinal

    expected={e['id']:e for e in oracle['expectedSourceDecisions']}
    actual=sql('''SELECT e.event,e.source_key,e.ordinal,e.kind,e.day,e.currency,
               jsonb_agg(jsonb_build_array(l.account,l.amount) ORDER BY l.position)
               FROM webos_accounting.event e JOIN webos_accounting.event_line l USING(event)
               WHERE e.route=%s GROUP BY e.event ORDER BY e.ordinal,e.source_key''',(route,)).fetchall()
    assert len(actual)==len(expected)==26
    for _,key,ordinal,kind,day,currency,lines in actual:
        e=expected[key]
        assert (ordinal,kind,day.isoformat(),currency,lines)==(int(e['firstAcceptedRevision'].split('.')[-1]),e['kind'],
            e['date'],e['currency'],[[mapping[l[0]],l[1]] for l in e['lines']])
    check.append('all 26 journal decisions and ordered money lines match 32 source editions')
    deliver=lambda event: first('SELECT webos_accounting.deliver(%s,%s)',(team,event))
    event=actual[0][0]
    with actor(outsider):
        refused('other account cannot deliver a known event','42501',lambda:deliver(event))
        refused('runtime cannot read raw outgoing events','42501',lambda:sql('SELECT * FROM webos_accounting.event'))
    with actor(session):
        closed=deepcopy(desired)
        closed['books'][0]['document']['backup']['settings']['closeDate']='2027-06-30'
        closed_row=save(target,closed,dst)
        refused('closed destination preserves pending rent','WF409',lambda:deliver(event))
        reopened=save(target,desired,closed_row)
    sql("DELETE FROM webos_files.app_preview WHERE app='accounting' AND subject=%s",(owner,))
    with actor(session):
        assert first('SELECT webos_accounting.advance()') is None
        refused('withdrawn Accounting enrollment stops direct delivery','42501',lambda:deliver(event))
    sql("INSERT INTO webos_files.app_preview VALUES ('accounting',%s)",(owner,))
    with actor(session,rollback=True):
        deliver(event)
    session=login(owner)
    with actor(session):
        assert read_target()[1]==desired
    check.append('interrupted delivery leaves both receipt and book available to retry')
    for row in actual:
        with actor(session):
            receipt=deliver(row[0])
        with actor(session):
            assert deliver(row[0])==receipt
    with actor(session):
        info,accepted=read_target()
        assert info[1]==reopened[1]+len(expected)
        refused('stale Accounting save preserves accepted journals','WF409',lambda:save(target,desired,reopened))
    assert accepted['backup']==desired['backup'] and accepted['files']==desired['files']
    journals=accepted['books'][0]['document']['backup']['collections']['txns']
    assert len(journals)==len(expected)
    balances=Counter()
    for j in journals:
        if j['date']>'2027-06-30':
            continue
        for l in j['lines']:
            balances[l['accountId']]+=l['debit']-l['credit']
    assert balances=={mapping['acc-operating']:1040000,mapping['acc-ar']:40000,mapping['acc-rent']:-1080000}
    check.append('June rent, cash and outstanding balance reconcile in the reopened second location')
    with actor(session):
        edited=deepcopy(accepted)
        edited['books'][0]['document']['backup']['collections']['txns'][0]['memo']='Changed after posting'
        refused('posted journal edit requires a correction','WF409',lambda:save(target,edited,info))
        save(uuid.uuid4() if catalog else label+' copy.propertymgmt',bytes(rows[-1][2]))
        restored=save(source,bytes(rows[0][2]),src)
        src=save(source,bytes(rows[-1][2]),restored)
    assert count('event')==26
    check.append('unbound copy and full historical replay do not post twice')
    with actor(session):
        modified=deepcopy(accepted)
        journal=modified['books'][0]['document']['backup']['collections']['txns'][0]
        journal['lines'][0]['contactId']='reassigned'
        refused('posted debit cannot be reassigned to a different contact','WF409',lambda:save(target,modified,info))
        modified=deepcopy(accepted)
        modified['books'][0]['document']['backup']['settings']['currency']='EUR'
        refused('posted dollars cannot be relabeled as euros','WF409',lambda:save(target,modified,info))
    independent=uuid.uuid4() if catalog else label+' independent.propertymgmt'
    opening_source=json.loads(bytes(rows[0][2]))
    opening_source['projectId']='side-'+str(team)
    with actor(session):
        other_file=save(independent,opening_source)
        alias_route=route_for(independent,other_file,info)
    earlier=json.loads(bytes(rows[1][2]))
    period,original_payment=next((k,t) for k,v in earlier['collections'].items() if k.startswith('tx.')
                                  for t in v if t.get('ref')=='BANK-08')
    duplicate=deepcopy(opening_source)
    aliased=deepcopy(original_payment)
    aliased['id']='independent-08'
    duplicate['collections'].setdefault(period,[]).append(aliased)
    with actor(session):
        alias_row=save(independent,duplicate,other_file)
    assert count('event')==26
    assert first('SELECT canonical FROM webos_accounting.source_decision WHERE route=%s AND source_key=%s',
        (alias_route,aliased['id']))==next(row[0] for row in actual if row[1]==original_payment['id'])
    check.append('independent source receipt resolves to the original bank event')
    bad=deepcopy(aliased)
    bad['id']='disputed-08'
    for l in bad['lines']:
        l['amount']+=1 if l['amount']>0 else -1
    duplicate['collections'][period].append(bad)
    with actor(session):
        refused('conflicting cents on the same bank reference require review','WF409',lambda:save(independent,duplicate,alias_row))
    missing=json.loads(bytes(rows[-1][2]))
    missing['collections'][period]=[t for t in missing['collections'][period] if t['id']!=original_payment['id']]
    with actor(session):
        refused('deleting a posted receipt from a new source edition requires a correction','WF409',lambda:save(source,missing,src))
    final=json.loads(bytes(rows[-1][2]))
    txns=[entry for coll,entries in final['collections'].items() if coll.startswith('tx.') for entry in entries]
    p=next(t for t in txns if t.get('ref')=='BANK-08')
    p.update(voided=True,voidedAt='2027-07-03T12:00:00.000Z')
    with actor(session):
        src=save(source,final,src)
    reversal=first("SELECT event FROM webos_accounting.event WHERE route=%s AND kind='reverse'",(route,))
    with actor(session):
        reversed_receipt=deliver(reversal)
        assert deliver(reversal)==reversed_receipt
        info,final_book=read_target()
    tx=final_book['books'][0]['document']['backup']['collections']['txns']
    reverse=next(t for t in tx if t.get('reversalOf'))
    original=next(t for t in tx if t['id']==reverse['reversalOf'])
    assert [(l['accountId'],l['debit'],l['credit']) for l in original['lines']]==[
        (l['accountId'],l['credit'],l['debit']) for l in reverse['lines']]
    check.append('voiding BANK-08 posts one exact linked reversal; retry returns its accepted revision')
    assert count('event')==27 and len(tx)==27
    print(json.dumps({'database':database,'acceptedSourceEditions':32,'originalEvents':26,'linkedReversals':1,
        'sourceRepeats':oracle['repeatedObservations'],'juneBilledCents':1080000,'juneReceivedCents':1040000,'juneDueCents':40000,
        'destinationFile':str(info[0]),'destinationEdition':info[1],'checks':check},indent=2))
    db.close()

def vendor_checks(db, actor, session, outsider, team, label, rows, src, dst, source, target,
                  save, read_target, refused, chart, checks, route_for, posting_status):
    sql=db.execute
    def first(stmt,args=()):
        return sql(stmt,args).fetchone()[0]
    accounts={'acc-ap':chart['Accounts Payable'],'acc-operating':chart['Checking'],'acc-repairs':chart['Repairs and Maintenance']}
    def configure(mapping,source_rev=src,dest_rev=dst):
        return route_for(source,source_rev,dest_rev,'vendor',mapping)
    def deliver(event):
        return first('SELECT webos_accounting.deliver(%s,%s)',(team,event))
    def event_for(kind):
        return first("SELECT event FROM webos_accounting.event WHERE route=%s AND kind=%s",(route,kind))
    def transactions(doc):
        return [tx for key,entries in doc['collections'].items() if key.startswith('tx.') for tx in entries]
    with actor(outsider):
        refused('outside business cannot enable vendor payments','42501',lambda:configure(accounts))
    with actor(session):
        refused('accounts payable must map to a payable account','22023',lambda:configure(dict(accounts,**{'acc-ap':chart['Sales']})))
        refused('payment bank must map to a bank','22023',lambda:configure(dict(accounts,**{'acc-operating':chart['Repairs and Maintenance']})))
        route=configure(accounts)
        assert configure(accounts)==route
        refused('runtime cannot read private dependencies','42501',lambda:sql('TABLE webos_accounting.prerequisite'))
    assert first('SELECT count(*) FROM webos_accounting.route WHERE business=%s',(team,))==2
    for _,ordinal,body in rows[1:]:
        with actor(session):
            if ordinal==8:
                with db.transaction(force_rollback=True):
                    save(source,bytes(body),src)
                assert posting_status(source,'vendor')==[(0,0)]
            src=save(source,bytes(body),src)
    bill,payment=event_for('bill'),event_for('bill-payment')
    assert sql("SELECT e.ordinal,e.kind FROM webos_accounting.event e WHERE e.route=%s ORDER BY ordinal",(route,)).fetchall()==[(8,'bill'),(12,'bill-payment')]
    assert sql("SELECT required FROM webos_accounting.prerequisite WHERE event=%s",(payment,)).fetchall()==[(bill,)]
    with actor(session):
        refused('payment cannot arrive before its billed expense','WF409',lambda:deliver(payment))
        assert read_target()[0][1]==dst[1]
        receipt=deliver(bill)
        assert deliver(bill)==receipt
        assert deliver(payment)!=receipt
        for _ in range(35):
            if first('SELECT webos_accounting.advance()') is None: break
        latest,doc=read_target()
        assert latest[1]==29
        rent=posting_status(source,'rent')
        vendor=posting_status(source,'vendor')
        assert rent==[(26,0)] and vendor==[(2,0)]
    journals=doc['books'][0]['document']['backup']['collections']['txns']
    def values(asof):
        by_id={v:k for k,v in chart.items()}
        totals=Counter()
        for tx in journals:
            if tx['date']<=asof:
                for line in tx['lines']:
                    totals[by_id[line['accountId']]]+=line['debit']-line['credit']
        return totals
    assert values('2027-06-07')['Accounts Payable']==-18000
    assert values('2027-06-11')['Accounts Payable']==0
    assert values('2027-06-30')==Counter({'Checking':1022000,'Accounts Receivable':40000,'Sales':-1080000,
                                         'Repairs and Maintenance':18000,'Accounts Payable':0})
    checks.extend(['32 signed source editions produce 26 rent journals and two vendor journals',
                   'June income, expense, outstanding rent, checking and payable match independent slips'])
    final=json.loads(bytes(rows[-1][2]))
    settled=next(t for t in transactions(final) if t['kind']=='bill-payment')
    billed=next(t for t in transactions(final) if t['kind']=='bill')
    with actor(session):
        underpaid=deepcopy(final)
        pay=next(t for t in transactions(underpaid) if t['id']==settled['id'])
        for line in pay['lines']: line['amount']+=1 if line['amount']<0 else -1
        pay['allocations'][0]['amount']-=1
        refused('posted settlement cannot silently lose a cent','WF409',lambda:save(source,underpaid,src))
        settled.update(voided=True,voidedAt='2027-07-03T12:00:00.000Z')
        billed.update(voided=True,voidedAt='2027-07-03T12:00:00.000Z')
        src=save(source,final,src)
    reverse_bill=first('SELECT event FROM webos_accounting.event WHERE reverses=%s',(bill,))
    reverse_payment=first('SELECT event FROM webos_accounting.event WHERE reverses=%s',(payment,))
    assert first('SELECT required FROM webos_accounting.prerequisite WHERE event=%s',(reverse_bill,))==reverse_payment
    with actor(session):
        refused('bill void waits for settlement void','WF409',lambda:deliver(reverse_bill))
        deliver(reverse_payment);deliver(reverse_bill)
        info,after=read_target()
        journals=after['books'][0]['document']['backup']['collections']['txns']
        assert values('2027-07-03')['Checking']==1040000 and values('2027-07-03')['Repairs and Maintenance']==0
        assert values('2027-07-03')['Accounts Payable']==0
        old=save(source,bytes(rows[0][2]),src)
        src=save(source,bytes(rows[-1][2]),old)
        assert info[1]==31 and read_target()[0][1]==31
        save(uuid.uuid4() if isinstance(source,uuid.UUID) else label+' unbound.propertymgmt',bytes(rows[-1][2]))
    assert first('SELECT count(*) FROM webos_accounting.event WHERE route=%s',(route,))==4
    checks.append('dated reversals compensate the two postings, and historical restore or copy emits no extra journals')
    multi=json.loads(bytes(rows[-1][2]))
    july=next(k for k in multi['collections'] if k=='tx.2027-07')
    new_bills=[]
    for house,amount in [('02',5000),('05',3000)]:
        bill_copy=deepcopy(billed)
        bill_copy.update(id='test-bill-'+house,date='2027-07-04',dueDate='2027-07-15',ref='JUL-'+house,
                         voided=False,voidedAt=None,workOrderId=None,propertyId='house-'+house)
        for line in bill_copy['lines']:
            line.update(propertyId='house-'+house,unitId='unit-'+house,amount=amount if line['amount']>0 else -amount)
        multi['collections'][july].append(bill_copy)
        new_bills.append(bill_copy)
    pay=deepcopy(settled)
    pay.update(id='test-multi-settlement',date='2027-07-05',ref='JUL-CHK',voided=False,voidedAt=None,allocations=[],lines=[])
    for bill_copy in new_bills:
        amount=bill_copy['lines'][0]['amount']
        pay['allocations'].append({'billId':bill_copy['id'],'amount':amount})
        for original_line in settled['lines']:
            line=deepcopy(original_line)
            line.update(propertyId=bill_copy['lines'][0]['propertyId'],unitId=bill_copy['lines'][0]['unitId'],
                        amount=amount if line['accountId']=='acc-ap' else -amount)
            if line['accountId']=='acc-ap':line['billId']=bill_copy['id']
            pay['lines'].append(line)
    multi['collections'][july].insert(0,pay)
    with actor(session):
        pay['date']='2027-07-03'
        refused('a settlement dated before its bills rolls back the source save','22023',lambda:save(source,multi,src))
        pay['date']='2027-07-05'
        src=save(source,multi,src)
    details=dict(sql('SELECT source_key,event FROM webos_accounting.event WHERE route=%s AND source_key LIKE %s',(route,'test-%')).fetchall())
    assert len(details)==3
    multi_event=details[pay['id']]
    with actor(session):
        deliver(details[new_bills[0]['id']])
        refused('one of two accepted bills cannot release the entire settlement','WF409',lambda:deliver(multi_event))
        deliver(details[new_bills[1]['id']]);deliver(multi_event)
        _,doc=read_target()
        entry=next(t for t in doc['books'][0]['document']['backup']['collections']['txns'] if t['id']=='webos-'+str(multi_event))
        assert [(line['debit'],line['credit']) for line in entry['lines']]==[(5000,0),(0,5000),(3000,0),(0,3000)]
        assert all(new_bills[i]['id'] in entry['lines'][2*i]['description'] for i in range(2))
    checks.append('one settlement preserves ordered allocations on two separate bills and two distinct houses')
    print(json.dumps({'database':db.info.dbname,'team':str(team),'sourceEditions':32,'JuneCheckingCents':1022000,
                      'JunePayableCents':0,'JuneRepairsCents':18000,'rentEvents':26,'vendorEvents':2,
                      'reversals':2,'checks':checks},indent=2))
