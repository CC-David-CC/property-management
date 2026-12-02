BEGIN;

-- Legacy native opt-in is retained during preview. A registered release
-- applies the same native format to ordinary users' catalog and Files paths.
CREATE FUNCTION webos_property.native_available_to(owner_id text) RETURNS boolean
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF webos_files.app_released_to('property-management',owner_id) THEN RETURN true; END IF;
    PERFORM FROM webos_property.native_access WHERE subject=owner_id FOR SHARE;
    RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION webos_property.native_available_to(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION webos_property.require_native_access(owner_id text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT webos_property.native_available_to(owner_id) THEN
        RAISE EXCEPTION 'Native project unavailable' USING ERRCODE='42501';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.capture_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE tracked boolean;
BEGIN
    IF NEW.codec='property-management/1-json-1' THEN RETURN NEW; END IF;
    SELECT EXISTS(SELECT FROM webos_property.native_revision WHERE owner_subject=NEW.subject AND item=NEW.id) INTO tracked;
    IF NOT tracked AND NOT EXISTS (SELECT FROM webos_files.location WHERE subject=NEW.subject AND id=NEW.id
        AND lower(name) LIKE '%.propertymgmt') THEN RETURN NEW; END IF;
    IF NEW.codec IS NOT NULL THEN RAISE EXCEPTION 'File belongs to another app' USING ERRCODE='22023'; END IF;
    IF webos_property.native_available_to(NEW.subject) THEN
        PERFORM webos_property.import_revision(NEW.subject,NEW.id,NEW.ordinal);
    ELSIF tracked THEN RAISE EXCEPTION 'Native project write unavailable' USING ERRCODE='42501'; END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.adopt_location() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE version_number bigint;
BEGIN
    IF lower(NEW.name) NOT LIKE '%.propertymgmt' THEN RETURN NEW; END IF;
    IF NOT webos_property.native_available_to(NEW.subject) THEN RETURN NEW; END IF;
    SELECT max(ordinal) INTO version_number FROM webos_files.revision WHERE subject=NEW.subject AND id=NEW.id;
    IF version_number IS NOT NULL AND NOT EXISTS (SELECT FROM webos_property.native_revision
      WHERE (owner_subject,item,ordinal)=(NEW.subject,NEW.id,version_number)) THEN
        PERFORM webos_property.import_revision(NEW.subject,NEW.id,version_number);
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.open_native(names text[], file_id uuid, wanted bigint) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); snap bigint; entry record;
BEGIN
    SELECT snapshot INTO snap FROM webos_property.native_revision WHERE (owner_subject,item,ordinal)=(who,file_id,wanted);
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM webos_property.require_native_access(who);
    SELECT * INTO STRICT entry FROM webos_files.file_info(names);
    IF (entry.id,entry.ordinal) IS DISTINCT FROM (file_id,wanted) THEN
        RAISE EXCEPTION 'File revision changed' USING ERRCODE='WF409'; END IF;
    RETURN webos_property.export_snapshot(snap)::text;
END;
$$;

CREATE OR REPLACE FUNCTION webos_property.list_assignments() RETURNS TABLE(business uuid,business_name text,project uuid,
    file_name text,book text,work_order text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.actor('read');
BEGIN
    RETURN QUERY SELECT b.id,b.name,p.project,entry.label,j.book,j.work_order FROM webos_property.assignment j
      JOIN webos_teams.project p USING(business,project) JOIN webos_teams.business b ON b.id=p.business
      JOIN webos_property.current_work_book entry ON (entry.subject,entry.id)=(p.owner_subject,p.item)
      JOIN webos_teams.project_grant g ON (g.business,g.project,g.subject)=(j.business,j.project,j.worker)
      JOIN webos_teams.member m ON (m.business,m.subject)=(p.business,p.owner_subject)
      JOIN webos_files.home h ON h.subject=p.owner_subject JOIN webos_files.home_permission hp ON hp.subject=h.subject
      WHERE j.worker=who AND g.command='property-management.complete-work-order' AND m.role='manager' AND webos_teams.available_to(p.owner_subject)
        AND h.enabled AND h.state='ready' AND hp.operation='read' AND hp.allowed
      ORDER BY b.id,p.project,j.book,j.work_order;
END;
$$;

COMMIT;
