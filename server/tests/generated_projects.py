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


def verify(database, opening, original_pdf, *, catalog=False, registered=False, retirement=False, migration=None):
    named_rehearsal = re.fullmatch(r'webos_qa_property_generated[0-9]{2}', database)
    release_restore = registered and database == 'webos_qa_lantern_financing_verified01'
    if retirement:
        expected,count = (('webos_qa_retired_inventory_package01',240) if migration else
                          ('webos_qa_retired_property_package01',241))
        if database!=expected or not registered:
            raise ValueError('Use the isolated Property retirement restore')
    elif not (named_rehearsal or release_restore):
        raise ValueError('Use a disposable Property rehearsal database')
    checks = []
    cleanup_seconds = []
    codec = 'property-management/1-json-1'
    pdf_digest = sha256(original_pdf).hexdigest()
    with psycopg.connect(dbname=database) as db:
        sql = db.execute
        if retirement:
            sql("SET LOCAL statement_timeout='65s'")
            assert sql('SELECT count(*) FROM webos_release.migration').fetchone()==(count,)
            if migration:
                sql('SET LOCAL ROLE webos_live_migrator')
                sql(migration)
                sql('RESET ROLE')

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

        if registered:
            actors = ['user:' + str(uuid4()) for _ in range(3)]
            for subject in actors:
                sql('INSERT INTO webos_identity.account(subject,username,password_hash,created) VALUES(%s,%s,%s,1)',
                    (subject, 'qaproperty' + uuid4().hex[:12], 'unusable'))
            owner, worker, outsider = actors
        else:
            owner, worker = sql('''SELECT c.owner_subject,r.actor FROM webos_property.completion c
                JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
                WHERE c.owner_subject<>r.actor LIMIT 1''').fetchone()
            outsider = one("""SELECT subject FROM webos_property.native_access
                            WHERE subject NOT IN (%s,%s) LIMIT 1""", owner, worker)
        epochs = sql('SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t CROSS JOIN webos_files.admission_authority a').fetchone()
        sessions = {}

        def act(subject, ready=True):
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
            if ready and registered and one('SELECT webos_files.open_home()') == 'pending':
                one("SELECT webos_files.finish_tree_home(ARRAY['Documents'])")

        if registered and not retirement:
            act(owner)
            catalog_list = 'SELECT * FROM webos_property.list_projects(NULL)'
            denied('An ordinary account cannot list the unpublished app', '42501', lambda: sql(catalog_list))
            sql('RESET ROLE')
            sql("INSERT INTO webos_files.app_preview VALUES('property-management',%s)", (owner,))
            act(owner)
            denied('The legacy native grant still applies during a preview', '42501', lambda: sql(catalog_list))
            sql('RESET ROLE')
            sql('DELETE FROM webos_files.app_preview WHERE subject=%s', (owner,))
            sql("INSERT INTO webos_files.released_app VALUES ('property-management')")
            sql('INSERT INTO webos_teams.registered_access VALUES (true)')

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
        if catalog:
            catalog_id = uuid4()
            title = 'Fictional properties'
            create = 'SELECT * FROM webos_property.save_project(%s,%s,%s,%s)'
            open_catalog = 'SELECT * FROM webos_property.open_project(%s,%s)'
            initial = (catalog_id, title, None, json.dumps(doc).encode())
            act(owner)
            saved = sql(create,initial).fetchone()
            check('A lost create reply can be retried without a second revision',sql(create,initial).fetchone()==saved)
            check('The first revision appears in the app catalog',
                  saved in sql('SELECT * FROM webos_property.list_projects(NULL)').fetchall())
            received = sql(open_catalog,(catalog_id,saved[2])).fetchone()
            check('The catalog generates the exact accepted data and attachment',
                  received[:5]==saved and sha256(received[5]).hexdigest()==saved[3] and json.loads(received[5])==doc)
            changed = copy.deepcopy(doc)
            changed['collections']['properties'][0]['notes'] = 'The new inspection note'
            later = sql(create,(catalog_id,title,saved[2],json.dumps(changed).encode())).fetchone()
            check('An edited catalog book advances one revision',later[2]==f'{catalog_id}.2')
            denied('A stale owner edit preserves the accepted catalog revision','WF409',lambda:sql(
                create,(catalog_id,title,saved[2],initial[3])))
            denied('Wrong-app content does not advance the catalog revision','22023',lambda:sql(
                create,(catalog_id,title,later[2],json.dumps({**changed,'app':'records'}).encode())))
            act(outsider)
            denied('A guessed catalog ID does not cross account scopes','WF404',lambda:sql(open_catalog,(catalog_id,None)))
            sql('RESET ROLE')
            check('The catalog has no Files location or full project blob',sql("""
                SELECT count(*)=2 AND bool_and(opaque_digest IS NULL)
                    AND NOT EXISTS(SELECT FROM webos_files.location WHERE id=%s)
                FROM webos_files.revision WHERE id=%s
            """,(catalog_id,catalog_id)).fetchone()[0])
            catalog_team = uuid4()
            act(owner)
            one('SELECT webos_teams.create_business(%s,%s)',catalog_team,title)
            one('SELECT webos_teams.set_worker(%s,%s,true)',catalog_team,worker)
            assign_catalog = 'SELECT webos_property.assign_app_work(%s,%s,%s,%s,%s,%s)'
            denied('An earlier revision cannot bind a catalog work order','WF409',lambda:one(
                assign_catalog,catalog_team,catalog_id,saved[2],'main','repair-qa',worker))
            catalog_project = one(assign_catalog,catalog_team,catalog_id,later[2],'main','repair-qa',worker)
            assignment = (catalog_team,catalog_project,'main','repair-qa')
            open_work = 'SELECT * FROM webos_property.open_work(%s,%s,%s,%s)'
            complete = 'SELECT webos_property.complete_work(%s,%s,%s,%s,%s,%s)'
            act(outsider)
            denied('A different account cannot open an assigned catalog work order','42501',lambda:sql(open_work,assignment))
            act(worker)
            assignments = sql('SELECT * FROM webos_property.list_assignments()').fetchall()
            check('The worker sees the assignment under its app project title',
                  (catalog_team,title,catalog_project,title,'main','repair-qa') in assignments)
            check('The assigned command returns only the work order projection',
                  sql(open_work,assignment).fetchone()==(later[2],'Drain inspection','assigned',None))
            denied('The assignment grants no access to the owner catalog document','WF404',
                   lambda:sql(open_catalog,(catalog_id,None)))
            result = one(complete,*assignment,later[2],'2027-06-02')
            check('A duplicate catalog work completion returns the accepted revision',
                  result==f'{catalog_id}.3' and one(complete,*assignment,later[2],'2027-06-02')==result)
            act(owner)
            completed = json.loads(sql(open_catalog,(catalog_id,result)).fetchone()[5])
            completed_job = completed['collections']['workOrders'][0]
            check('Catalog completion changes only the assigned job',completed_job.pop('status')=='completed' and
                  completed_job.pop('completedOn')=='2027-06-02' and bool(completed_job.pop('updatedAt')))
            completed_job['status'] = 'assigned'
            check('The owner reopens the exact remaining facts and original PDF',completed==changed)
            denied('An owner save based before the worker action preserves completion','WF409',lambda:sql(
                create,(catalog_id,title,later[2],json.dumps(changed).encode())))
            with db.transaction(force_rollback=retirement):
                one('SELECT webos_teams.set_worker(%s,%s,false)',catalog_team,worker)
                act(worker)
                denied('Removing membership revokes catalog work access immediately','42501',lambda:sql(open_work,assignment))
                denied('A revoked catalog worker cannot replay a prior write','42501',
                       lambda:one(complete,*assignment,later[2],'2027-06-02'))
            sql('RESET ROLE')
            check('Exactly one catalog completion credits the signed worker',one('''
                SELECT count(*) FROM webos_property.completion c
                JOIN webos_files.revision r ON (r.subject,r.id,r.ordinal)=(c.owner_subject,c.item,c.ordinal)
                WHERE (r.subject,r.id,r.ordinal,r.actor)=(%s,%s,3,%s)
            ''',owner,catalog_id,worker)==1)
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
        with db.transaction(force_rollback=retirement):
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
        if registered and not retirement:
            sql("DELETE FROM webos_files.released_app WHERE app='property-management'")
            act(owner)
            denied('Policy rollback closes the app to the ordinary account', '42501', lambda: sql(catalog_list))
            sql('RESET ROLE')
            check('Policy rollback preserves the completed named property project',
                  sha256(one('SELECT webos_files.revision_bytes(%s,%s,%s)', owner, current[0], current[1])).hexdigest() == current[2])
        if retirement:
            def catalog_info(row):
                return row[0],int(row[2].rsplit('.',1)[1]),row[3],row[4]

            def read_exact(row):
                body=one('SELECT webos_files.revision_bytes(%s,%s,%s)',owner,*row[:2])
                assert (sha256(body).hexdigest(),len(body))==row[2:4],row
                return json.loads(body)

            def ordinals(row):
                return [r[0] for r in sql('SELECT ordinal FROM webos_files.revision WHERE (subject,id)=(%s,%s) ORDER BY ordinal',
                                           (owner,row[0]))]

            def renewal(query,*args):
                with db.transaction():
                    sql('SET LOCAL ROLE webos_live_renewal')
                    assert sql('SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user').fetchone()==(False,False)
                    result=one(query,*args)
                    sql('RESET ROLE')
                    return result

            def purge():
                started=time.perf_counter()
                result=renewal('SELECT webos_credit.purge_retired_files(%s)',owner)
                cleanup_seconds.append(round(time.perf_counter()-started,3))
                return result

            # Use both actual signed completion paths from the existing suite.
            selected_team,selected_project,selected_label = (catalog_team,catalog_project,title) if catalog else (team,project,name)
            ledger_collections={key:[] for key in one('SELECT webos_accounting.collections()')}
            ledger_collections['accounts']=[{'id':'cash','type':'bank'},{'id':'ar','type':'ar'},{'id':'rent','type':'income'}]
            act(owner)
            if catalog:
                selected=catalog_info(sql(open_catalog,(catalog_id,None)).fetchone())
            else:
                selected=current[:4]
            accepted_completion=token(selected)
            saved_head=selected[1]
            ledger_item=uuid4()
            accounts={'app':'accounting','version':1,'projectId':str(uuid4()),'backup':{
                'format':'puter-bookkeeping-backup','version':1,'settings':{'currency':'USD'},
                'collections':ledger_collections}}
            ledger=catalog_info(sql('SELECT * FROM webos_accounting.save_project(%s,%s,NULL,%s)',
                                    (ledger_item,'Synthetic legal trust ledger',json.dumps(accounts).encode())).fetchone())
            mapping=json.dumps({'acc-operating':'cash','acc-ar':'ar','acc-rent':'rent'})

            def source_route(row,names,app_item):
                return one('SELECT webos_property.configure_catalog_destination(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',
                           'rent',selected_team,names,app_item,token(row),'main',ledger_item,token(ledger),'@primary',mapping,None)

            route_id=source_route(selected,None if catalog else [name],catalog_id if catalog else None)
            raw=b'%PDF-1.4\n% Synthetic unissued lease '+uuid4().hex.encode()
            draft=copy.deepcopy(doc)
            draft['projectId']=str(uuid4())
            for lease in draft['collections']['leases']:
                lease['draft']=True
            draft['collections']['leases'][0]['attachments'][0]['size']=len(raw)
            draft['files']['accepted-lease.pdf']=base64.b64encode(raw).decode()
            legacy=save('Private adoption draft.txt',draft)
            private_name='Private adoption draft.propertymgmt'
            one('SELECT webos_files.change_location(%s,%s,%s,%s)',
                ['Private adoption draft.txt'],legacy[2],[private_name],token(legacy))
            check('An opaque legacy draft acquires Property ownership on normal rename',
                  json.loads(one('SELECT webos_property.open_native(%s,%s,%s)',[private_name],*legacy[:2]))==draft)
            unused_route=source_route(legacy,[private_name],None)
            deny_project=lambda:one('SELECT webos_property.purge_private_project(%s,%s)',owner,legacy[0])
            denied('Files runtime cannot call the Property purge directly','42501',deny_project)

            def save_selected(body,previous):
                if catalog:
                    return catalog_info(sql(create,(catalog_id,title,token(previous),json.dumps(body).encode())).fetchone())
                return save(name,body,previous)[:4]

            if catalog:
                working=json.loads(sql(open_catalog,(catalog_id,None)).fetchone()[5])
            else:
                working=open_doc(name,selected)
            lease=working['collections']['leases'][0]
            scope={'propertyId':lease['propertyId'],'unitId':lease['unitId']}
            charge={'id':'retired-rent-charge','kind':'charge','date':'2027-06-01','leaseId':lease['id'],
                    'lines':[dict(scope,accountId='acc-ar',amount=120000,forAccountId='acc-rent'),
                             dict(scope,accountId='acc-rent',amount=-120000)]}
            payment={'id':'retired-rent-payment','kind':'payment','date':'2027-06-02','leaseId':lease['id'],
                     'bankAccountId':'acc-operating',
                     'lines':[dict(scope,accountId='acc-operating',amount=80000),
                              dict(scope,accountId='acc-ar',amount=-80000,forAccountId='acc-rent')]}
            working['collections']['transactions']=[charge,payment]
            working['collections']['reconciliations']=[dict(id='retired-june-close', accountId='acc-operating',
                statementDate='2027-06-30',status='reconciled',statementBalance=80000,reconciledOn='2027-06-30',
                clearedBalance=80000,cleared=[payment['id']])]
            posted=save_selected(working,selected)
            private_later=copy.deepcopy(working)
            private_later['collections']['workOrders'].append(dict(id='unissued-repair',title='Private proposed repair',
                status='new',propertyId=property_id,unitId=unit_id))
            unissued=save_selected(private_later,posted)
            if catalog:
                one(assign_catalog,selected_team,catalog_id,token(unissued),'main','unissued-repair',worker)
            else:
                one('SELECT webos_property.assign_work(%s,%s,%s,%s,%s,%s)',
                    selected_team,[name],token(unissued),'main','unissued-repair',worker)

            sql('RESET ROLE')
            check('The adopted opaque draft is classified before expiry',
                  one("SELECT app FROM webos_files.preview_item WHERE (subject,id)=(%s,%s)",owner,legacy[0])=='property-management')
            check('Historical opaque Property editions are registered for cleanup',not one("""
                SELECT EXISTS(SELECT FROM webos_property.native_revision n JOIN webos_files.revision r
                  ON (r.subject,r.id,r.ordinal)=(n.owner_subject,n.item,n.ordinal) WHERE r.codec IS NULL
                  AND NOT EXISTS(SELECT FROM webos_files.preview_item p
                                 WHERE (p.subject,p.id,p.app)=(r.subject,r.id,'property-management')))
            """))
            denied('Renewal cannot purge an active owner','42501',purge)
            one('SELECT webos_credit.finish_signup(%s)',owner)
            fee=str(uuid4())
            one("SELECT webos_ledger.reserve_charge(%s,%s,9801,'Synthetic prior charge')",fee,owner)
            one("SELECT webos_ledger.finish_charge(%s,%s,'posted')",fee,owner)
            due=one('UPDATE webos_credit.account_lifetime SET paid_through='
                    'floor(extract(epoch FROM clock_timestamp()))-60 WHERE subject=%s RETURNING paid_through',owner)
            def expire():
                return renewal('SELECT webos_credit.process_due(%s,%s)',owner,due)
            check('Pending rent charge and partial payment defer the exhausted landlord',
                  expire()=='deferred' and one('SELECT count(*) FROM webos_accounting.event WHERE route=%s',route_id)==2)
            act(owner)
            assert one('SELECT webos_accounting.advance()')==0
            assert one('SELECT webos_accounting.advance()')==0
            check('Normal Accounting retry processes both journal entries once',one('SELECT webos_accounting.advance()') is None)
            sql('RESET ROLE')
            with db.transaction(force_rollback=True):
                sql("UPDATE webos_files.home_permission SET allowed=false WHERE subject=%s AND operation='read'",(owner,))
                check('Retirement cannot publish receipts after the original Files read grant was removed',
                      expire()=='retiring' and one('SELECT count(*) FROM webos_property.retired_work_scope WHERE business=%s',
                                                   selected_team)==0)
            check('Retirement succeeds after posting and the repeat skips',expire()=='retiring' and expire()=='skipped')
            check('Command grants never publish the private property book',
                  one("SELECT count(*) FROM webos_teams.retired_project_entry WHERE subject=%s AND kind='property-management'",owner)==0)
            swept=purge()
            assert swept['removed']>=1 and swept['deferred']==0,swept
            check('The opaque private lease draft, unused route and PDF are removed',
                  not ordinals(legacy) and not one('SELECT EXISTS(SELECT FROM webos_accounting.route WHERE route=%s)',unused_route)
                  and not one('SELECT EXISTS(SELECT FROM webos_files.content WHERE digest=%s)',sha256(raw).hexdigest()))
            check('The signed completion and posted close survive while the new repair draft is removed',
                  {saved_head,posted[1]}.issubset(ordinals(posted)) and unissued[1] not in ordinals(posted))
            check('An unfinished assignment is removed without closing the worker’s completed receipt',
                  not one('SELECT EXISTS(SELECT FROM webos_property.assignment WHERE (business,project,work_order)='
                          "(%s,%s,'unissued-repair'))",selected_team,selected_project))
            check('The exact signed lease and repair completion regenerate at the accepted checksum',
                  read_exact(selected)['files']['accepted-lease.pdf']==base64.b64encode(original_pdf).decode())
            check('The closed statement and 800 USD partial receipt match their accepted edition',
                  read_exact(posted)['collections']['reconciliations']==working['collections']['reconciliations'])
            check('Both exact destination receipts and the original posting amounts remain',
                  one('SELECT count(*) FROM webos_accounting.event e JOIN webos_accounting.delivery d USING(event) '
                      'WHERE e.route=%s AND e.ordinal=%s',route_id,posted[1])==2
                  and dict(sql('SELECT l.account,sum(l.amount) FROM webos_accounting.event_line l '
                               'JOIN webos_accounting.event e USING(event) WHERE e.route=%s GROUP BY l.account',(route_id,)))
                      =={'ar':40000,'cash':80000,'rent':-120000})
            with db.transaction():
                act(owner,ready=False)
                denied('The retired manager’s old session cannot reopen Property','42501',
                       lambda:one('SELECT webos_files.file_info(%s)',[name]))
                sql('RESET ROLE')
            lookup='SELECT * FROM webos_property.open_work(%s,%s,%s,%s)'
            scope_args=(selected_team,selected_project,'main','repair-qa')
            act(outsider)
            denied('A guessed repair ID does not expose a retired work receipt','42501',lambda:one(lookup,*scope_args))
            act(worker)
            check('The matching worker reopens the exact scoped signed completion',
                  sql(lookup,scope_args).fetchone()==(accepted_completion,'Drain inspection','completed','2027-06-02')
                  and (selected_team,selected_project,selected_label,'main','repair-qa') in sql(
                      'SELECT business,project,file_name,book,work_order FROM webos_property.list_assignments()').fetchall())
            denied('The retired work receipt cannot be changed or resubmitted','42501',
                   lambda:one(command,*scope_args,accepted_completion,'2027-06-03'))
            sql('RESET ROLE')
            sql('DELETE FROM webos_teams.member WHERE (business,subject)=(%s,%s)',(selected_team,worker))
            act(worker)
            denied('Revoking the original membership closes the preserved receipt','42501',lambda:one(lookup,*scope_args))
            sql('RESET ROLE')
            check('A repeated cleanup leaves every preserved item intact',purge()==dict(
                removed=0,directories=0,content=0,preserved=swept['preserved'],deferred=0))
            sql('SET CONSTRAINTS ALL IMMEDIATE')
        db.rollback()
    result=dict(checks=checks, originalPDFDigest=pdf_digest, novelWholeProjectBlobs=0, checkDataRolledBack=True)
    if retirement:
        result['cleanupSeconds']=cleanup_seconds
    return result
