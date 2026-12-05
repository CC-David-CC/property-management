"""Property projects, maintenance and posting commands for the signed WebOS gateway."""
import base64
import json
import re
from datetime import date
from uuid import UUID

from webos_storage.policy import Denied, exact, parts
from webos_storage.team_projects import set_worker_membership

POSTING_ROUTE_FIELDS = ('revision','book','destination','destinationRevision','destinationBook','accounts','referenceDomain')
POSTING_FIELDS = {
    'rent-route': ('business','path',*POSTING_ROUTE_FIELDS),
    'rent-status': ('business','path'),
    'vendor-route': ('business','path',*POSTING_ROUTE_FIELDS),
    'vendor-status': ('business','path'),
    'rent-app-route': ('business','project',*POSTING_ROUTE_FIELDS),
    'rent-app-status': ('business','project'),
    'vendor-app-route': ('business','project',*POSTING_ROUTE_FIELDS),
    'vendor-app-status': ('business','project'),
}
FIELDS = {
    **POSTING_FIELDS,
    'work-list': (), 'business-create': ('business', 'name'),
    'worker-membership': ('business', 'worker', 'active'),
    'work-assign': ('business', 'path', 'revision', 'book', 'job', 'worker'),
    'work-app-assign': ('business', 'project', 'revision', 'book', 'job', 'worker'),
    'work-open': ('business', 'project', 'book', 'job'),
    'work-complete': ('business', 'project', 'book', 'job', 'revision', 'date'),
}
PROJECT_FIELDS = {
    'project-list': ('after',),
    'project-open': ('project', 'expectedRevision'),
    'project-save': ('project', 'title', 'expectedRevision', 'data'),
}
VACANT_FIELDS = {
    'vacant-view': ('manager',),
    'vacant-options': ('business', 'project', 'revision'),
    'vacant-bind': ('business', 'project', 'revision', 'book', 'inspection', 'visit', 'technician', 'owner'),
    'vacant-open': ('visit',),
    'vacant-submit': ('visit', 'requestId', 'revision', 'fieldRevision', 'areas', 'followUp'),
    'vacant-offer': ('visit',),
}
MAX_PROJECT_BYTES = 32 * 1024 * 1024


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', value):
        raise Denied('Expected a local record ID')
    return value


def uuid(value):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise Denied('Expected a canonical identifier')
    return value


def project_receipt(row):
    project, title, revision, digest, size = row[:5]
    return {'id': str(project), 'title': title, 'acceptedRevision': revision, 'sha256': digest, 'bytes': size}


def project_request(store, principal, request):
    op = request['operation']
    exact(request, ['resource', 'operation', *PROJECT_FIELDS[op]])
    if op == 'project-list':
        after = request['after']
        with store.tree(principal) as db:
            rows = db.execute('SELECT * FROM webos_property.list_projects(%s)',
                              (None if after is None else uuid(after),)).fetchall()
        return {'projects': [project_receipt(row) for row in rows[:64]],
                'next': str(rows[63][0]) if len(rows) > 64 else None}

    project = uuid(request['project'])
    expected = request['expectedRevision']
    if expected is not None and (not isinstance(expected, str) or
                                 not re.fullmatch(re.escape(project) + r'\.[1-9][0-9]{0,18}', expected)):
        raise Denied('Expected the accepted project revision')
    if op == 'project-open':
        with store.tree(principal) as db:
            row = db.execute('SELECT * FROM webos_property.open_project(%s,%s)', (project, expected)).fetchone()
        return {**project_receipt(row), 'data': base64.b64encode(row[5]).decode('ascii')}

    title, encoded = request['title'], request['data']
    if not isinstance(title, str) or not 1 <= len(title) <= 120 or title != title.strip():
        raise Denied('Expected a project title')
    if not isinstance(encoded, str) or not 0 < len(encoded) <= 4 * ((MAX_PROJECT_BYTES + 2) // 3):
        raise Denied('Expected a bounded Property Management backup')
    try:
        payload = base64.b64decode(encoded, validate=True)
    except ValueError:
        raise Denied('Invalid Property Management backup encoding') from None
    with store.mutation(principal) as db:
        row = db.execute('SELECT * FROM webos_property.save_project(%s,%s,%s,%s)',
                         (project, title, expected, payload)).fetchone()
    if store.on_project_activity:
        store.on_project_activity(principal)
    return project_receipt(row)


def account_id(value):
    if not isinstance(value, str) or not value.startswith('user:'):
        raise Denied('Expected a WebOS account ID')
    uuid(value[5:])
    return value


def vacant_request(store, principal, request):
    op = request['operation']
    exact(request, ['resource', 'operation', *VACANT_FIELDS[op]])
    if op == 'vacant-view':
        manager = request['manager']
        if type(manager) is not bool:
            raise Denied('Choose an inspection view')
        args = (manager,)
    elif op in ('vacant-options', 'vacant-bind'):
        args = (uuid(request['business']), uuid(request['project']), request['revision'])
        if op == 'vacant-bind':
            args += (identifier(request['book']), identifier(request['inspection']), uuid(request['visit']),
                     account_id(request['technician']), account_id(request['owner']))
    elif op == 'vacant-submit':
        areas, follow = request['areas'], request['followUp']
        if not isinstance(areas, list) or not 1 <= len(areas) <= 100 or any(
            not isinstance(area, dict) or set(area) != {'name', 'condition', 'notes'} or
            any(not isinstance(value, str) or '\x00' in value or len(value) > 4000 for value in area.values())
            for area in areas
        ):
            raise Denied('Expected an area name, condition and observation for each scheduled area')
        if follow is not None and (not isinstance(follow, str) or '\x00' in follow or not 1 <= len(follow) <= 4000):
            raise Denied('Choose an area that needs follow-up')
        args = (uuid(request['visit']), uuid(request['requestId']), request['revision'], request['fieldRevision'],
                json.dumps(areas), follow)
    else:
        args = (uuid(request['visit']),)
    for key in ('revision', 'fieldRevision'):
        if key in request and (not isinstance(request[key], str) or
                               not re.fullmatch(r'[0-9a-f-]{36}\.[1-9][0-9]{0,18}', request[key])):
            raise Denied('Expected an accepted project revision')
    # Both the function name and parameter count come from the fixed API above.
    function = op.replace('-', '_')
    placeholders = ','.join(['%s'] * len(args))
    with store.tree(principal) as db:
        row = db.execute(f'SELECT webos_property.{function}({placeholders})', args).fetchone()
    return {'result': row[0]}


def dispatch(store, principal, request):
    op = request.get('operation')
    if op in PROJECT_FIELDS:
        return project_request(store, principal, request)
    if op in VACANT_FIELDS:
        return vacant_request(store, principal, request)
    if op not in FIELDS:
        raise Denied('Unknown maintenance operation')
    exact(request, ['resource', 'operation', *FIELDS[op]])
    with store.tree(principal) as db:
        if op == 'work-list':
            businesses = db.execute('SELECT * FROM webos_teams.my_businesses()').fetchall()
            assignments = db.execute('SELECT * FROM webos_property.list_assignments()').fetchall()
            rent_posting = bool(getattr(store, 'on_project_activity', None)) and db.execute(
                "SELECT webos_files.preview_available('accounting')").fetchone()[0]
            vendor_posting = rent_posting and db.execute(
                "SELECT to_regprocedure('webos_property.configure_postings(text,uuid,text[],text,text,text[],text,text,jsonb,text)') IS NOT NULL").fetchone()[0]
            return {'rentPosting': rent_posting, 'vendorPosting': vendor_posting,
                    'businesses': [{'id': str(key), 'name': name, 'role': role} for key, name, role in businesses],
                    'assignments': [{'business': str(team), 'name': name, 'project': str(project), 'file': filename,
                                     'book': book, 'job': job}
                                    for team, name, project, filename, book, job in assignments]}
        team = uuid(request['business'])
        if op in POSTING_FIELDS:
            if not getattr(store, 'on_project_activity', None):
                raise Denied('Rent posting unavailable')
            catalog = 'project' in request
            source = uuid(request['project']) if catalog else list(parts(request['path']))
            family = op.split('-',1)[0]
            if op.endswith('-status'):
                query = ('SELECT * FROM webos_property.app_posting_status(%s,%s,%s)' if catalog else
                         'SELECT * FROM webos_accounting.posting_status(%s,%s,%s)')
                rows = db.execute(query,(team,source,family)).fetchall()
                return {'routes': [dict(book=b,destinationBook=d,posted=p,pending=n,issue=i) for b,d,p,n,i in rows]}
            mapping = request['accounts']
            if not isinstance(mapping,dict) or not 1 <= len(mapping) <= 1000 or any(
                not isinstance(k,str) or not isinstance(v,str) or not 1 <= len(v) <= 128 or not 1 <= len(k) <= 64
                for k,v in mapping.items()):
                raise Denied('Choose source and destination accounts')
            domain = request['referenceDomain']
            if domain is not None and (not isinstance(domain,str) or not 1 <= len(domain.strip()) <= 120 or domain.strip()!=domain):
                raise Denied('Expected a bank reference domain')
            source_book = identifier(request['book'])
            target_book = request['destinationBook']
            if target_book != '@primary':
                target_book = identifier(target_book)
            destination = request['destination']
            if isinstance(destination, dict):
                exact(destination, ('project',))
                args = (family,team,None if catalog else source,source if catalog else None,
                        request['revision'],source_book,uuid(destination['project']),request['destinationRevision'],
                        target_book,json.dumps(mapping),domain)
                route, = db.execute('SELECT webos_property.configure_catalog_destination(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',args).fetchone()
                return {'route':str(route)}
            args = (
                team,source,request['revision'],source_book,list(parts(destination)),
                request['destinationRevision'],target_book,json.dumps(mapping),domain)
            if catalog:
                route, = db.execute('SELECT webos_property.configure_app_postings(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',(family,*args)).fetchone()
            elif family == 'vendor':
                route, = db.execute('SELECT webos_property.configure_postings(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',(family,*args)).fetchone()
            else:
                route, = db.execute('SELECT webos_property.route_rent(%s,%s,%s,%s,%s,%s,%s,%s,%s)',args).fetchone()
            return {'route':str(route)}
        if op == 'business-create':
            name = request['name']
            if not isinstance(name, str) or not 1 <= len(name) <= 120 or name.strip() != name:
                raise Denied('Expected a business name')
            db.execute('SELECT webos_teams.create_business(%s,%s)', (team, name))
            return {'business': team}
        if 'worker' in request:
            worker = request['worker']
            if not isinstance(worker, str) or not worker.startswith('user:'):
                raise Denied('Expected a worker account ID')
            uuid(worker[5:])
        if op == 'worker-membership':
            if type(request['active']) is not bool:
                raise Denied('Expected membership state')
            return set_worker_membership(db, team, worker, request['active'])
        book, job = identifier(request['book']), identifier(request['job'])
        if op == 'work-assign':
            project, = db.execute('SELECT webos_property.assign_work(%s,%s,%s,%s,%s,%s)',
                                  (team, list(parts(request['path'])), request['revision'], book, job, worker)).fetchone()
            return {'project': str(project)}
        if op == 'work-app-assign':
            project, = db.execute('SELECT webos_property.assign_app_work(%s,%s,%s,%s,%s,%s)',
                                  (team, uuid(request['project']), request['revision'], book, job, worker)).fetchone()
            return {'project': str(project)}
        key = (team, uuid(request['project']), book, job)
        if op == 'work-open':
            revision, title, status, completed = db.execute('SELECT * FROM webos_property.open_work(%s,%s,%s,%s)', key).fetchone()
            details, = db.execute('SELECT webos_property.vacant_work_details(%s,%s,%s,%s)', key).fetchone()
            result = {'revision': revision, 'title': title, 'status': status, 'completedOn': completed}
            if details:
                result['inspection'] = details
            return result
        day = request['date']
        if not isinstance(day, str) or date.fromisoformat(day).isoformat() != day:
            raise Denied('Expected a calendar date')
        revision, = db.execute('SELECT webos_property.complete_work(%s,%s,%s,%s,%s,%s)',
                               (*key, request['revision'], day)).fetchone()
        return {'revision': revision}


def read_native_project(db, names, item, ordinal):
    """Build the current owner's project from its accepted relational snapshot."""
    model, = db.execute('SELECT webos_property.open_native(%s,%s,%s)', (names, item, ordinal)).fetchone()
    return model
