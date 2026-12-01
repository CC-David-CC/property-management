"""Verify generated Property Files against a disposable copy of a live rehearsal."""
import base64
import copy
from hashlib import sha256
import json
import re
import secrets
import time
from uuid import uuid4

import psycopg


def verify(database, opening, original_pdf):
    if not re.fullmatch(r'webos_qa_property_generated[0-9]{2}', database):
        raise ValueError('Use a disposable Property rehearsal database')
    checks = []
    codec = 'property-management/1-json-1'
    pdf_digest = sha256(original_pdf).hexdigest()
    with psycopg.connect(dbname=database) as db:
        sql = db.execute

        def one(query, *values):
            return sql(query, values).fetchone()[0]

        def check(label, result):
            assert result, label
            checks.append(label)

        def denied(label, state, action):
            try:
                with db.transaction():
                    action()
            except psycopg.Error as error:
                check(label, error.sqlstate == state)
            else:
                raise AssertionError(label)

        owner, worker = sql('''SELECT c.owner_subject,r.actor FROM webos_property.completion c
            JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
            WHERE c.owner_subject<>r.actor LIMIT 1''').fetchone()
        outsider = one("""SELECT subject FROM webos_property.native_access
                        WHERE subject NOT IN (%s,%s) LIMIT 1""", owner, worker)
        epochs = sql('SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t CROSS JOIN webos_files.admission_authority a').fetchone()
        sessions = {}

        def act(subject):
            sql('RESET ROLE')
            if subject not in sessions:
                sid = str(uuid4())
                x, y = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
                sql('''INSERT INTO webos_identity.registered_session(token_digest,sid,subject,account_generation,deadline,key_x,key_y)
                       SELECT %s,%s,subject,generation,%s,%s,%s FROM webos_identity.account WHERE subject=%s''',
                    (secrets.token_urlsafe(32),sid,int(time.time())+600,x,y,subject))
                sessions[subject] = (subject,sid,x,y,*epochs)
            sql('SET LOCAL ROLE webos_live_files')
            assert sql('SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user').fetchone() == (False,False)
            keys = ('subject','session','key_x','key_y','tree_epoch','admission_epoch')
            for key, value in zip(keys, sessions[subject], strict=True):
                one('SELECT set_config(%s,%s,true)', 'webos_files.'+key, value)

        def token(row):
            return f'{row[0]}.{row[1]}'

        def save(path, doc, previous=None):
            body = doc if isinstance(doc,bytes) else json.dumps(doc,indent=2).encode()
            return sql('SELECT * FROM webos_files.accept_transfer(%s,%s,%s,%s,%s)',
                       ([path],previous[2] if previous else None,body,sha256(body).hexdigest(),token(previous) if previous else None)).fetchone()

        def open_doc(path, row):
            body = one('SELECT webos_files.open_generated(%s,%s,%s)', [path], *row[:2])
            assert sha256(body).hexdigest() == row[2]
            return json.loads(body)

        name = 'Property generated QA '+str(uuid4())[:8]+'.propertymgmt'
        doc = copy.deepcopy(opening)
        collection = doc['collections']
        property_id = collection['properties'][0]['id']
        unit_id = collection['units'][0]['id']
        collection['properties'][0]['amenities'] = ['Accessible entrance','EV charging']
        collection['properties'][1]['amenities'] = []
        collection['properties'][0]['notes'] = 'Historical scalar note'
        collection['workOrders'] = [dict(id='repair-qa', title='Drain inspection', status='assigned', propertyId=property_id,
            unitId=unit_id, items=[dict(description='Valve',qty=2,amount=2250),dict(description='Labor',qty=1,amount=6500)],
            notes=[dict(id='requested',text='Reported on Tuesday',at='2027-06-01T14:05:00.000Z',by='Fictional manager')])]
        collection['inspections'] = [dict(id='inspection-qa',propertyId=property_id,unitId=unit_id,
            areas=[dict(name='Hall',condition='good',notes=''),dict(name='Loading bay',condition=None,notes='Check hinge')])]
        collection['budgets'] = [dict(id='budget-qa',propertyId=property_id,year=2027,lines=[
            dict(accountId='acc-rent',monthly=10000),
            dict(accountId='acc-ar',months=[i*100 for i in range(12)])])]
        doc['settings']['lists'] = dict(vendorCategories=['Plumbing','Electrical'],taskCategories=[],leadSources=['Walk-in'])
        doc['files'] = {'accepted-lease.pdf':base64.b64encode(original_pdf).decode()}
        collection['leases'][0]['attachments'] = [dict(id='lease-qa',path='accepted-lease.pdf',name='Lease.pdf',
                                                           size=len(original_pdf),type='application/pdf')]
        team = uuid4()
        act(owner)
        first = save(name, doc)
        check('Runtime regenerated the complete native book and exact attachment',first[4] and open_doc(name,first)==doc)
        one('SELECT webos_teams.create_business(%s,%s)', team, name)
        one('SELECT webos_teams.set_worker(%s,%s,true)', team, worker)
        project = one('SELECT webos_property.assign_work(%s,%s,%s,%s,%s,%s)', team, [name], token(first),'main','repair-qa',worker)
        denied('The runtime has no direct access to normalized lists','42501',lambda:one('SELECT count(*) FROM webos_property.record_list_entry'))
        bad = copy.deepcopy(doc)
        bad['collections']['workOrders'][0]['items'][0]['hiddenParts'] = ['unvalidated']
        denied('Nested parts are rejected without accepting a partial edition','22023',lambda:save(name,bad,first))
        denied('Wrong app is refused','22023',lambda:save(name,{**doc,'app':'records'},first))
        denied('Missing original is refused','22023',lambda:save(name,{**doc,'files':{}},first))

        act(outsider)
        denied('A second owner with the assigned identifiers cannot use the work command','42501',lambda:one(
            'SELECT webos_property.open_work(%s,%s,%s,%s)',team,project,'main','repair-qa'))
        act(worker)
        worker_view = sql('SELECT * FROM webos_property.open_work(%s,%s,%s,%s)',(team,project,'main','repair-qa')).fetchone()
        check('The worker sees only the assigned item fields',worker_view==(token(first),'Drain inspection','assigned',None))
        command = 'SELECT webos_property.complete_work(%s,%s,%s,%s,%s,%s)'
        work = (team,project,'main','repair-qa',token(first),'2027-06-02')
        result = one(command,*work)
        check('Retry returned the same accepted revision',result==f'{first[0]}.2' and one(command,*work)==result)
        act(owner)
        current = sql('SELECT * FROM webos_files.file_info(%s)',([name],)).fetchone()
        now = open_doc(name,current)
        updated = now['collections']['workOrders'][0]
        check('Only the assigned work-order status, date and update stamp changed',
              updated['status']=='completed' and updated['completedOn']=='2027-06-02' and 'updatedAt' in updated)
        original_row = collection['workOrders'][0]
        for field in ('status','completedOn','updatedAt'):
            updated.pop(field)
            original_row.pop(field,None)
        check('Work and private financial facts otherwise remained identical',now==doc)
        denied('Competing owner save is stale','WF409',lambda:save(name,doc,first))
        one('SELECT webos_teams.set_worker(%s,%s,false)',team,worker)
        act(worker)
        denied('Retry after membership removal is refused','42501',lambda:one(command,*work))

        sql('RESET ROLE')
        check('Both Files revisions have no whole-project bytes',one('''SELECT count(*) FROM webos_files.revision r
            WHERE (r.subject,r.id)=(%s,%s) AND r.codec=%s AND r.opaque_digest IS NULL AND NOT EXISTS
            (SELECT FROM webos_files.content c WHERE c.digest=r.digest)''',owner,first[0],codec)==2)
        check('Exactly one worker completion has the actual actor',one('''SELECT count(*) FROM webos_property.completion c
            JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
            WHERE (r.subject,r.id,r.ordinal,r.actor)=(%s,%s,2,%s)''',owner,first[0],worker)==1)
        row_sets = sql('''WITH b AS (SELECT book FROM webos_property.native_revision n JOIN webos_property.book k USING(snapshot)
                              WHERE (n.owner_subject,n.item,n.ordinal)=(%s,%s,2))
              SELECT (SELECT count(*) FROM b JOIN webos_property.record_list USING(book)),
                     (SELECT count(*) FROM b JOIN webos_property.record_list_entry USING(book)),
                     (SELECT count(*) FROM b JOIN webos_property.budget_month USING(book)),
                     (SELECT count(*) FROM b JOIN webos_property.book_list USING(book))''',(owner,first[0])).fetchone()
        check('Ordered amenities, notes, parts, areas, budget months and settings are independent rows',row_sets==(5,7,12,3))
        check('The PDF is present exactly once with its original digest and bytes',one('''SELECT count(*) FROM webos_files.content
              WHERE digest=%s AND bytes=%s''',pdf_digest,original_pdf)==1)

        route = sql('''SELECT p.owner_subject,e.id,e.name,e.ordinal,e.digest,r.starting_ordinal FROM webos_accounting.route r
            JOIN webos_teams.project p ON (p.business,p.project)=(r.business,r.source_project)
            JOIN webos_files.current_entry e ON (e.subject,e.id)=(p.owner_subject,p.item)
            JOIN webos_accounting.source_decision d ON d.route=r.route
            WHERE p.kind='property-management' AND r.purpose='rent' AND e.parent IS NULL AND d.canonical IS NOT NULL
            GROUP BY 1,2,3,4,5,6 ORDER BY count(*) DESC LIMIT 1''').fetchone()
        route_owner, item, path, head, digest, previous = route
        archived = one('SELECT webos_files.revision_bytes(%s,%s,%s)',route_owner,item,previous)
        before = one('SELECT count(*) FROM webos_accounting.event')
        act(route_owner)
        restored = save(path,archived,(item,head,digest))
        check('An opaque edition regenerates without reissuing any financial event',
              restored[4] and restored[5] and open_doc(path,restored)==json.loads(archived))
        sql('RESET ROLE')
        check('No Accounting event was reissued by restoring the earlier routed version',one('SELECT count(*) FROM webos_accounting.event')==before)
        check('The earlier accepted bytes remain exact',one('SELECT webos_files.revision_bytes(%s,%s,%s)',route_owner,item,previous)==archived)
        db.rollback()
    return dict(checks=checks, originalPDFDigest=pdf_digest, novelWholeProjectBlobs=0, checkDataRolledBack=True)
