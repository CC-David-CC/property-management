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


def rehearse(database, opening, oracle):
    if not re.fullmatch(r'webos_qa_rent_accounting_[0-9]{2}', database):
        raise ValueError('Expected a private rent posting rehearsal database')
    db = psycopg.connect(dbname=database, autocommit=True)
    sql = db.execute
    first = lambda command, args=(): sql(command, args).fetchone()[0]
    check = []
    team = uuid.uuid4()
    label = 'Vale QA ' + str(team)[:8]
    source, target = label + '.propertymgmt', label + '.accountingbook'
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
        return sql('SELECT * FROM webos_files.accept_file(%s,%s,%s,%s,%s)',
                   ([name],old[2] if old else None,body,hashlib.sha256(body).hexdigest(),revision(old) if old else None)).fetchone()

    def read_target():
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

    def route_for(name,src,dst):
        return first('SELECT webos_property.route_rent(%s,%s,%s,%s,%s,%s,%s,%s,%s)',
                     (team,[name],revision(src),'main',[target],revision(dst),'vale',json.dumps(mapping),'QA statement'))

    with actor(session):
        first('SELECT webos_teams.create_business(%s,%s)',(team,label))
        src=save(source,bytes(rows[0][2]))
        dst=save(target,desired)
        route=route_for(source,src,dst)
        assert read_target()[1]==desired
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
        save(label+' copy.propertymgmt',bytes(rows[-1][2]))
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
    independent=label+' independent.propertymgmt'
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
