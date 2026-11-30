"""Narrow maintenance commands through the existing signed WebOS gateway."""
import json
import re
from datetime import date
from uuid import UUID

from webos_storage.policy import Denied, exact, parts

FIELDS = {
    'rent-route': ('business','path','revision','book','destination','destinationRevision','destinationBook','accounts','referenceDomain'),
    'rent-status': ('business','path'),
    'vendor-status': ('business','path'),
    'work-list': (), 'business-create': ('business', 'name'),
    'worker-membership': ('business', 'worker', 'active'),
    'work-assign': ('business', 'path', 'revision', 'book', 'job', 'worker'),
    'work-open': ('business', 'project', 'book', 'job'),
    'work-complete': ('business', 'project', 'book', 'job', 'revision', 'date'),
}
FIELDS['vendor-route'] = FIELDS['rent-route']


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', value):
        raise Denied('Expected a local record ID')
    return value


def uuid(value):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise Denied('Expected a canonical identifier')
    return value


def dispatch(store, principal, request):
    op = request.get('operation')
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
        if op in ('rent-route','rent-status','vendor-route','vendor-status'):
            if not getattr(store, 'on_project_activity', None):
                raise Denied('Rent posting unavailable')
            source = list(parts(request['path']))
            family = op.split('-',1)[0]
            if op.endswith('-status'):
                if family == 'vendor':
                    rows = db.execute("SELECT * FROM webos_accounting.posting_status(%s,%s,'vendor')",(team,source)).fetchall()
                else:
                    rows = db.execute('SELECT * FROM webos_accounting.route_status(%s,%s)',(team,source)).fetchall()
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
            args = (
                team,source,request['revision'],source_book,list(parts(request['destination'])),
                request['destinationRevision'],target_book,json.dumps(mapping),domain)
            if family == 'vendor':
                route, = db.execute("SELECT webos_property.configure_postings('vendor',%s,%s,%s,%s,%s,%s,%s,%s,%s)",args).fetchone()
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
            db.execute('SELECT webos_teams.set_worker(%s,%s,%s)', (team, worker, request['active']))
            return {'active': request['active']}
        book, job = identifier(request['book']), identifier(request['job'])
        if op == 'work-assign':
            project, = db.execute('SELECT webos_property.assign_work(%s,%s,%s,%s,%s,%s)',
                                  (team, list(parts(request['path'])), request['revision'], book, job, worker)).fetchone()
            return {'project': str(project)}
        key = (team, uuid(request['project']), book, job)
        if op == 'work-open':
            revision, title, status, completed = db.execute('SELECT * FROM webos_property.open_work(%s,%s,%s,%s)', key).fetchone()
            return {'revision': revision, 'title': title, 'status': status, 'completedOn': completed}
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
