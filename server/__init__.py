"""Narrow maintenance commands through the existing signed WebOS gateway."""
import re
from datetime import date
from uuid import UUID

from webos_storage.policy import Denied, exact, parts

FIELDS = {
    'work-list': (), 'business-create': ('business', 'name'),
    'worker-membership': ('business', 'worker', 'active'),
    'work-assign': ('business', 'path', 'revision', 'book', 'job', 'worker'),
    'work-open': ('business', 'project', 'book', 'job'),
    'work-complete': ('business', 'project', 'book', 'job', 'revision', 'date'),
}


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
            return {'businesses': [{'id': str(key), 'name': name, 'role': role} for key, name, role in businesses],
                    'assignments': [{'business': str(team), 'name': name, 'project': str(project), 'file': filename,
                                     'book': book, 'job': job}
                                    for team, name, project, filename, book, job in assignments]}
        team = uuid(request['business'])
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
