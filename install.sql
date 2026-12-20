-- Run once via tracker.py --install inside a single transaction.
-- Use the trusted role that owns the application schema, not a public application login.
CREATE SCHEMA yeclaw_cost;
REVOKE ALL ON SCHEMA yeclaw_cost FROM PUBLIC;

CREATE TABLE yeclaw_cost.policy (
    group_id bigint PRIMARY KEY CHECK (group_id>0),
    account_id bigint NOT NULL CHECK (account_id>0),
    max_rate numeric(10,4) NOT NULL CHECK (max_rate>0 AND max_rate<=999999.9999),
    enabled boolean NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE yeclaw_cost.baseline (
    group_id bigint PRIMARY KEY REFERENCES yeclaw_cost.policy(group_id),
    account_id bigint NOT NULL,
    base_price numeric(10,4) NOT NULL CHECK (base_price>0),
    base_cost numeric(10,4) NOT NULL CHECK (base_cost>0),
    last_price numeric(10,4) NOT NULL CHECK (last_price>0),
    last_cost numeric(10,4) NOT NULL CHECK (last_cost>0),
    last_probe timestamptz NOT NULL,
    reset_reason text,
    require_newer_than timestamptz
);
CREATE TABLE yeclaw_cost.events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    group_id bigint NOT NULL,
    account_id bigint NOT NULL,
    action text NOT NULL,
    reason text NOT NULL,
    observed_at timestamptz NOT NULL,
    previous_cost numeric(10,4),
    cost numeric(10,4) NOT NULL,
    before_rate numeric(10,4) NOT NULL,
    after_rate numeric(10,4) NOT NULL,
    base_price numeric(10,4) NOT NULL,
    base_cost numeric(10,4) NOT NULL
);
CREATE INDEX yeclaw_cost_history ON yeclaw_cost.events(group_id,id DESC);

-- Invalidate only an existing anchor. No user, key, URL or account JSON is retained.
CREATE FUNCTION yeclaw_cost.invalidate() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $invalidate$
BEGIN
    IF TG_RELID='public.account_groups'::regclass THEN
        IF TG_OP='UPDATE' AND (OLD.group_id,OLD.account_id) IS NOT DISTINCT FROM
            (NEW.group_id,NEW.account_id) THEN RETURN NULL; END IF;
        IF TG_OP<>'INSERT' THEN
            UPDATE yeclaw_cost.baseline SET reset_reason='binding_changed' WHERE group_id=OLD.group_id;
        END IF;
        IF TG_OP<>'DELETE' THEN
            UPDATE yeclaw_cost.baseline SET reset_reason='binding_changed' WHERE group_id=NEW.group_id;
        END IF;
    ELSIF TG_RELID='public.accounts'::regclass THEN
        IF (OLD.platform,OLD.type,OLD.proxy_id,OLD.credentials,OLD.status,OLD.deleted_at,
            OLD.extra->'upstream_billing_probe_enabled',OLD.extra->'upstream_billing_rate_sync_enabled')
           IS DISTINCT FROM
           (NEW.platform,NEW.type,NEW.proxy_id,NEW.credentials,NEW.status,NEW.deleted_at,
            NEW.extra->'upstream_billing_probe_enabled',NEW.extra->'upstream_billing_rate_sync_enabled') THEN
            UPDATE yeclaw_cost.baseline SET reset_reason='source_changed',
                   require_newer_than=clock_timestamp() WHERE account_id=NEW.id;
        END IF;
        IF OLD.deleted_at IS DISTINCT FROM NEW.deleted_at THEN
            UPDATE yeclaw_cost.baseline b SET reset_reason='binding_changed'
             WHERE EXISTS (SELECT 1 FROM public.account_groups ag
                            WHERE ag.group_id=b.group_id AND ag.account_id=NEW.id);
        END IF;
    ELSIF TG_RELID='public.groups'::regclass THEN
        IF (OLD.profit_control_enabled,OLD.status,OLD.subscription_type,OLD.platform,OLD.deleted_at)
           IS DISTINCT FROM
           (NEW.profit_control_enabled,NEW.status,NEW.subscription_type,NEW.platform,NEW.deleted_at) THEN
            UPDATE yeclaw_cost.baseline SET reset_reason='group_changed' WHERE group_id=NEW.id;
        ELSIF NEW.rate_multiplier IS DISTINCT FROM OLD.rate_multiplier THEN
            -- Also fires on our own increase. The new anchor state is stored after the update.
            UPDATE yeclaw_cost.baseline SET reset_reason='manual_price' WHERE group_id=NEW.id;
        END IF;
    ELSIF TG_RELID='yeclaw_cost.policy'::regclass THEN
        IF (OLD.account_id,OLD.enabled) IS DISTINCT FROM (NEW.account_id,NEW.enabled) THEN
            UPDATE yeclaw_cost.baseline SET reset_reason='policy_changed' WHERE group_id=NEW.group_id;
        END IF;
    END IF;
    RETURN NULL;
END;
$invalidate$;
REVOKE ALL ON FUNCTION yeclaw_cost.invalidate() FROM PUBLIC;
CREATE TRIGGER yeclaw_cost_policy AFTER UPDATE OF account_id,enabled ON yeclaw_cost.policy
FOR EACH ROW EXECUTE FUNCTION yeclaw_cost.invalidate();
CREATE TRIGGER yeclaw_cost_group AFTER UPDATE OF profit_control_enabled,status,subscription_type,
 platform,deleted_at,rate_multiplier ON public.groups
FOR EACH ROW EXECUTE FUNCTION yeclaw_cost.invalidate();
CREATE TRIGGER yeclaw_cost_binding AFTER INSERT OR DELETE OR UPDATE OF account_id,group_id ON public.account_groups
FOR EACH ROW EXECUTE FUNCTION yeclaw_cost.invalidate();
CREATE TRIGGER yeclaw_cost_account AFTER UPDATE OF platform,type,proxy_id,credentials,status,deleted_at,extra ON public.accounts
FOR EACH ROW EXECUTE FUNCTION yeclaw_cost.invalidate();

-- Only the stored allowlist can authorize a price increase. Runtime parameters must agree.
CREATE FUNCTION yeclaw_cost.run(
    wanted_group bigint, expected_account bigint, expected_limit numeric, expected_enabled boolean,
    write_changes boolean
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,pg_temp SET timezone='UTC' AS $run$
DECLARE
    r yeclaw_cost.policy%ROWTYPE;
    st yeclaw_cost.baseline%ROWTYPE;
    g record;
    a record;
    n bigint;
    sole bigint;
    has_state boolean;
    observed timestamptz;
    expiry timestamptz;
    raw_cost numeric;
    cost_now numeric;
    mark_price numeric;
    mark_cost numeric;
    new_price numeric;
    candidate numeric;
    outcome text;
    note text;
    info jsonb;
BEGIN
    info:=jsonb_build_object('group_id',wanted_group,'action','paused');
    IF write_changes IS NULL THEN
        RETURN info||'{"reason":"invalid_mode"}'::jsonb;
    END IF;
    IF write_changes THEN
        IF current_setting('transaction_isolation')<>'read committed' THEN
            RETURN info||'{"reason":"need_read_committed"}'::jsonb;
        END IF;
        IF NOT pg_try_advisory_xact_lock(hashtextextended('yeclaw_cost/'||wanted_group::text,0)) THEN
            RETURN info||'{"reason":"busy"}'::jsonb;
        END IF;
        SELECT * INTO r FROM yeclaw_cost.policy WHERE group_id=wanted_group FOR SHARE;
    ELSE
        SELECT * INTO r FROM yeclaw_cost.policy WHERE group_id=wanted_group;
    END IF;
    IF r.group_id IS NULL OR (r.account_id,r.max_rate,r.enabled) IS DISTINCT FROM
       (expected_account,expected_limit,expected_enabled) THEN
        RETURN info||'{"reason":"rule_mismatch"}'::jsonb;
    END IF;
    IF NOT r.enabled THEN
        RETURN info||'{"action":"disabled","reason":"policy_disabled"}'::jsonb;
    END IF;
    info:=info||jsonb_build_object('account_id',r.account_id,'max_rate',r.max_rate::text);
    IF write_changes THEN
        -- Lock the upstream, then the group and its links, in the same order for every run.
        PERFORM id FROM public.accounts WHERE id=r.account_id FOR SHARE;
        PERFORM id FROM public.groups WHERE id=r.group_id FOR UPDATE;
        PERFORM ag.account_id FROM public.account_groups ag
         WHERE ag.group_id=r.group_id ORDER BY ag.account_id FOR SHARE OF ag;
        PERFORM ac.id FROM public.accounts ac JOIN public.account_groups ag ON ag.account_id=ac.id
         WHERE ag.group_id=r.group_id ORDER BY ac.id FOR SHARE OF ac;
    END IF;
    SELECT id,platform,subscription_type,status,rate_multiplier,profit_control_enabled
      INTO g FROM public.groups WHERE id=r.group_id AND deleted_at IS NULL;
    IF NOT FOUND OR g.status IS DISTINCT FROM 'active' OR g.subscription_type IS DISTINCT FROM 'standard'
       OR g.rate_multiplier IS NULL OR g.rate_multiplier<=0 OR g.rate_multiplier>999999.9999 THEN
        RETURN info||'{"reason":"invalid_group"}'::jsonb;
    END IF;
    info:=info||jsonb_build_object('price',g.rate_multiplier::text);
    IF g.profit_control_enabled IS NOT TRUE THEN
        RETURN info||'{"action":"disabled","reason":"profit_control_off"}'::jsonb;
    END IF;
    SELECT count(*),min(ac.id) INTO n,sole FROM public.account_groups ag
      JOIN public.accounts ac ON ac.id=ag.account_id AND ac.deleted_at IS NULL WHERE ag.group_id=r.group_id;
    IF n<>1 OR sole<>r.account_id THEN
        RETURN info||jsonb_build_object('reason','binding_mismatch','binding_count',n);
    END IF;
    SELECT platform,type,status,schedulable,rate_multiplier,
         extra->'upstream_billing_probe_enabled' AS probe_on,
         extra->'upstream_billing_rate_sync_enabled' AS sync_on,
         extra->'upstream_billing_probe' AS probe
      INTO a FROM public.accounts WHERE id=r.account_id AND deleted_at IS NULL;
    IF NOT FOUND OR a.type IS DISTINCT FROM 'apikey' OR a.platform IS DISTINCT FROM g.platform
       OR a.status IS DISTINCT FROM 'active' OR a.schedulable IS NOT TRUE THEN
        RETURN info||'{"reason":"invalid_account"}'::jsonb;
    END IF;
    IF a.probe_on IS DISTINCT FROM 'true'::jsonb OR a.sync_on IS DISTINCT FROM 'true'::jsonb THEN
        RETURN info||'{"reason":"sync_disabled"}'::jsonb;
    END IF;
    IF a.probe->>'status' IS DISTINCT FROM 'ok' OR a.probe#>>'{data,billing_scope}' IS DISTINCT FROM 'token'
       OR jsonb_typeof(a.probe#>'{data,resolved_rate_multiplier}') IS DISTINCT FROM 'number'
       OR jsonb_typeof(a.probe->'synced_rate_multiplier') IS DISTINCT FROM 'number' THEN
        RETURN info||'{"reason":"invalid_snapshot"}'::jsonb;
    END IF;
    raw_cost:=(a.probe #>> '{data,resolved_rate_multiplier}')::numeric;
    cost_now:=round(raw_cost,4);
    IF raw_cost>100 OR cost_now<=0 OR cost_now IS DISTINCT FROM a.rate_multiplier OR
       cost_now IS DISTINCT FROM (a.probe->>'synced_rate_multiplier')::numeric THEN
        RETURN info||'{"reason":"inconsistent_cost"}'::jsonb;
    END IF;
    BEGIN
        IF COALESCE(a.probe->>'received_at','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$'
           OR COALESCE(a.probe->>'fresh_until','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
            RETURN info||'{"reason":"invalid_time"}'::jsonb;
        END IF;
        observed:=(a.probe->>'received_at')::timestamptz;
        expiry:=(a.probe->>'fresh_until')::timestamptz;
    EXCEPTION WHEN data_exception THEN
        RETURN info||'{"reason":"invalid_time"}'::jsonb;
    END;
    info:=info||jsonb_build_object('cost',cost_now::text,'observed_at',observed,'fresh_until',expiry);
    IF expiry<=clock_timestamp() OR observed>clock_timestamp() OR expiry<=observed
       OR expiry-observed>interval '48 hours' THEN
        RETURN info||'{"reason":"stale_snapshot"}'::jsonb;
    END IF;
    -- Require durable invalidation, policy triggers and a real FK to serialize new bindings.
    IF current_setting('session_replication_role')<>'origin' OR
       NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid='public.groups'::regclass
             AND t.tgname='trg_groups_auth_cache_invalidation' AND t.tgenabled IN ('O','A')
             AND t.tgfoid='public.enqueue_group_auth_cache_invalidation()'::regprocedure)
       OR 4<>(SELECT count(*) FROM pg_trigger t WHERE t.tgenabled IN ('O','A')
              AND t.tgfoid='yeclaw_cost.invalidate()'::regprocedure
              AND (t.tgrelid,t.tgname) IN (('public.groups'::regclass,'yeclaw_cost_group'),
                   ('public.account_groups'::regclass,'yeclaw_cost_binding'),
                   ('public.accounts'::regclass,'yeclaw_cost_account'),
                   ('yeclaw_cost.policy'::regclass,'yeclaw_cost_policy')))
       OR NOT EXISTS (SELECT 1 FROM pg_constraint fk JOIN pg_attribute attr ON attr.attrelid=fk.conrelid
                   AND attr.attname='group_id' AND fk.conkey=ARRAY[attr.attnum]
                   WHERE fk.contype='f' AND fk.convalidated AND NOT fk.condeferrable AND
                     fk.conrelid='public.account_groups'::regclass AND fk.confrelid='public.groups'::regclass)
       OR to_regclass('public.auth_cache_invalidation_outbox') IS NULL
       OR to_regclass('public.scheduler_outbox') IS NULL THEN
        RETURN info||'{"reason":"dependencies_missing"}'::jsonb;
    END IF;
    IF write_changes THEN
        SELECT * INTO st FROM yeclaw_cost.baseline WHERE group_id=r.group_id FOR UPDATE;
    ELSE
        SELECT * INTO st FROM yeclaw_cost.baseline WHERE group_id=r.group_id;
    END IF;
    has_state:=st.group_id IS NOT NULL;
    IF has_state THEN
        info:=info||jsonb_build_object('previous_cost',st.last_cost::text,
              'previous_probe',st.last_probe,'base_price',st.base_price::text,'base_cost',st.base_cost::text);
        IF st.require_newer_than IS NOT NULL AND observed<=st.require_newer_than THEN
            RETURN info||'{"reason":"waiting_for_new_source"}'::jsonb;
        END IF;
        IF st.account_id=r.account_id AND observed<st.last_probe THEN
            RETURN info||'{"reason":"older_snapshot"}'::jsonb;
        END IF;
        IF st.account_id=r.account_id AND observed=st.last_probe AND st.last_cost<>cost_now THEN
            RETURN info||'{"reason":"inconsistent_time"}'::jsonb;
        END IF;
    END IF;
    new_price:=g.rate_multiplier;
    IF NOT has_state OR st.account_id<>r.account_id OR st.reset_reason IS NOT NULL
         OR st.last_price<>g.rate_multiplier THEN
        outcome:='baseline';
        note:=CASE WHEN NOT has_state THEN 'first_seen'
                   WHEN st.account_id<>r.account_id THEN 'binding_changed'
                   ELSE COALESCE(st.reset_reason,'manual_price') END;
        mark_price:=g.rate_multiplier;
        mark_cost:=cost_now;
    ELSIF observed=st.last_probe THEN
        RETURN info||jsonb_build_object('action','unchanged','reason','already_processed','new_price',new_price::text);
    ELSE
        mark_price:=st.base_price;
        mark_cost:=st.base_cost;
        outcome:='observe';
        note:=CASE WHEN cost_now<st.last_cost THEN 'decrease_held'
                   WHEN cost_now=st.last_cost THEN 'same_cost' ELSE 'covered' END;
        IF cost_now>st.last_cost THEN
            -- Exact numeric arithmetic, always use the original ratio.
            candidate:=round(mark_price*cost_now/mark_cost,4);
            info:=info||jsonb_build_object('candidate',candidate::text);
            IF candidate>g.rate_multiplier AND candidate>r.max_rate THEN
                RETURN info||'{"reason":"ceiling_exceeded"}'::jsonb;
            END IF;
            IF candidate>g.rate_multiplier THEN
                outcome:='raise';
                note:='cost_increased';
                new_price:=candidate;
            END IF;
        END IF;
    END IF;
    info:=info||jsonb_build_object('action',outcome,'reason',note,'new_price',new_price::text,
                'base_price',mark_price::text,'base_cost',mark_cost::text);
    IF NOT write_changes THEN RETURN info; END IF;
    IF expiry<=clock_timestamp() THEN RETURN jsonb_build_object('group_id',r.group_id,'action','paused','reason','stale_snapshot'); END IF;
    IF outcome='raise' THEN
        UPDATE public.groups SET rate_multiplier=new_price, updated_at=clock_timestamp()
         WHERE id=r.group_id AND profit_control_enabled AND rate_multiplier=g.rate_multiplier
           AND deleted_at IS NULL AND new_price>rate_multiplier AND new_price<=r.max_rate;
        IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM public.groups WHERE id=r.group_id AND rate_multiplier=new_price) THEN
            RAISE EXCEPTION 'group changed concurrently';
        END IF;
        INSERT INTO public.scheduler_outbox(event_type,group_id,payload)
        VALUES('group_changed',r.group_id,NULL);
    END IF;
    INSERT INTO yeclaw_cost.baseline(group_id,account_id,base_price,base_cost,last_price,last_cost,last_probe)
      VALUES(r.group_id,r.account_id,mark_price,mark_cost,new_price,cost_now,observed)
      ON CONFLICT(group_id) DO UPDATE SET account_id=EXCLUDED.account_id,base_price=EXCLUDED.base_price,
         base_cost=EXCLUDED.base_cost,last_price=EXCLUDED.last_price,last_cost=EXCLUDED.last_cost,
         last_probe=EXCLUDED.last_probe,reset_reason=NULL,require_newer_than=NULL;
    IF outcome<>'observe' OR st.last_cost IS DISTINCT FROM cost_now THEN
        INSERT INTO yeclaw_cost.events(group_id,account_id,action,reason,observed_at,previous_cost,cost,
                                       before_rate,after_rate,base_price,base_cost)
        VALUES(r.group_id,r.account_id,outcome,note,observed,st.last_cost,cost_now,
               g.rate_multiplier,new_price,mark_price,mark_cost);
    END IF;
    RETURN info;
END;
$run$;
REVOKE ALL ON FUNCTION yeclaw_cost.run(bigint,bigint,numeric,boolean,boolean) FROM PUBLIC;

CREATE FUNCTION yeclaw_cost.preview(bigint,bigint,numeric,boolean) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $$ SELECT yeclaw_cost.run($1,$2,$3,$4,false) $$;
CREATE FUNCTION yeclaw_cost.apply_rule(bigint,bigint,numeric,boolean) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $$ SELECT yeclaw_cost.run($1,$2,$3,$4,true) $$;
REVOKE ALL ON FUNCTION yeclaw_cost.preview(bigint,bigint,numeric,boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION yeclaw_cost.apply_rule(bigint,bigint,numeric,boolean) FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA yeclaw_cost FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA yeclaw_cost FROM PUBLIC;
