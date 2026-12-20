-- Optional retirement, run with the installer role after stopping all workers.
-- Preserve current selling prices, private schema, history and the last anchors.
-- Reinstalling over this schema is intentionally refused.
BEGIN;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='12s';
UPDATE yeclaw_cost.policy SET enabled=false,updated_at=clock_timestamp() WHERE enabled;
DROP TRIGGER yeclaw_cost_group ON public.groups;
DROP TRIGGER yeclaw_cost_binding ON public.account_groups;
DROP TRIGGER yeclaw_cost_account ON public.accounts;
COMMIT;
