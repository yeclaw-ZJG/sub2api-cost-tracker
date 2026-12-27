-- psql -X -v ON_ERROR_STOP=1 -d an_empty_test_database -f lab.sql
-- Standalone fixture. All changes, including the schema and triggers, roll back.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout='1s';
SET LOCAL statement_timeout='15s';
DO $check$
BEGIN
    IF to_regnamespace('yeclaw_cost') IS NOT NULL OR
       EXISTS (SELECT 1 FROM pg_class WHERE relnamespace='public'::regnamespace) OR
       EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace='public'::regnamespace) THEN
        RAISE EXCEPTION 'This test requires a new, empty, isolated PostgreSQL database';
    END IF;
END;
$check$;

CREATE TABLE public.groups (
    id bigint PRIMARY KEY, platform text, status text DEFAULT 'active',
    image_price_8k numeric(20,8), search_price_per_1k numeric(20,8),
    rate_multiplier numeric(10,4), profit_control_enabled boolean DEFAULT true,
    subscription_type text DEFAULT 'standard', updated_at timestamptz, deleted_at timestamptz
);
CREATE TABLE public.accounts (
    id bigint PRIMARY KEY, platform text, type text DEFAULT 'apikey',
    status text DEFAULT 'active', schedulable boolean DEFAULT true,
    rate_multiplier numeric(10,4), extra jsonb, proxy_id bigint, credentials jsonb, deleted_at timestamptz
);
CREATE TABLE public.account_groups (
    account_id bigint REFERENCES public.accounts(id),group_id bigint REFERENCES public.groups(id),
    PRIMARY KEY (account_id,group_id)
);
CREATE TABLE public.scheduler_outbox(event_type text,group_id bigint,payload jsonb);
CREATE TABLE public.auth_cache_invalidation_outbox(group_id bigint);
CREATE FUNCTION public.enqueue_group_auth_cache_invalidation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.rate_multiplier IS DISTINCT FROM NEW.rate_multiplier THEN
        INSERT INTO public.auth_cache_invalidation_outbox VALUES(OLD.id);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_groups_auth_cache_invalidation AFTER UPDATE ON public.groups
FOR EACH ROW EXECUTE FUNCTION public.enqueue_group_auth_cache_invalidation();

\ir install.sql

CREATE FUNCTION public.fixture_cost(v numeric, age integer) RETURNS void LANGUAGE sql AS $$
    UPDATE public.accounts SET rate_multiplier=v,extra=jsonb_build_object(
       'upstream_billing_probe_enabled',true,'upstream_billing_rate_sync_enabled',true,
       'upstream_billing_probe',jsonb_build_object('status','ok',
         'received_at',clock_timestamp()-make_interval(secs=>age),
         'fresh_until',clock_timestamp()-make_interval(secs=>age)+interval '1 hour',
         'synced_rate_multiplier',v,
         'data',jsonb_build_object('billing_scope','token','resolved_rate_multiplier',v)))
     WHERE id=10
$$;
CREATE FUNCTION public.expect(actual text,wanted text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF actual IS DISTINCT FROM wanted THEN RAISE EXCEPTION 'Expected %, got %',wanted,actual; END IF;
END;
$$;
INSERT INTO public.groups(id,platform,rate_multiplier,image_price_8k,search_price_per_1k) VALUES(1,'openai',1.25,0.8125,3.75);
INSERT INTO public.accounts(id,platform) VALUES(10,'openai'),(11,'openai');
INSERT INTO public.account_groups VALUES(10,1);
INSERT INTO yeclaw_cost.policy(group_id,account_id,max_rate,enabled) VALUES(1,10,2.5,true);

SELECT public.fixture_cost(0.5,60);
SELECT public.expect(yeclaw_cost.preview(1,10,2.5,true)->>'action','baseline');
SELECT public.expect((SELECT count(*)::text FROM yeclaw_cost.events),'0');
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'action','baseline');
SELECT public.fixture_cost(0.6,55);
SELECT public.expect(yeclaw_cost.preview(1,10,2.5,true)->>'new_price','1.5000');
SELECT public.expect((SELECT rate_multiplier::text FROM public.groups),'1.2500');
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'action','raise');
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'action','unchanged');
SELECT public.fixture_cost(0.42,50);
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'reason','decrease_held');
SELECT public.fixture_cost(0.55,45);
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'reason','covered');
SELECT public.fixture_cost(1.2,40);
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'reason','ceiling_exceeded');
SELECT public.expect(yeclaw_cost.apply_rule(1,10,8,true)->>'reason','rule_mismatch');
SELECT public.fixture_cost(0.8,8000);
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'reason','stale_snapshot');
INSERT INTO public.account_groups VALUES(11,1);
SELECT public.expect(yeclaw_cost.apply_rule(1,10,2.5,true)->>'reason','binding_mismatch');
SELECT public.expect((SELECT rate_multiplier::text FROM public.groups),'1.5000');
SELECT public.expect((SELECT count(*)::text FROM public.scheduler_outbox),'1');
SELECT public.expect((SELECT count(*)::text FROM public.auth_cache_invalidation_outbox),'1');
SELECT public.expect((SELECT image_price_8k::text FROM public.groups WHERE id=1),'0.81250000');
SELECT public.expect((SELECT search_price_per_1k::text FROM public.groups WHERE id=1),'3.75000000');
ROLLBACK;
\echo 'OK - disposable price-policy checks complete, database changes rolled back.'
