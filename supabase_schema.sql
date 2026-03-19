-- ============================================================
-- CaseFlow — Customer Service Case Management
-- Complete Supabase (PostgreSQL) Schema
-- Generated: 2026-03-17
-- ============================================================
-- Run this entire script in the Supabase SQL Editor.
-- It creates tables, indexes, RLS policies, and sample data.
-- ============================================================

-- ────────────────────────────────────────────────────────────
-- 0. EXTENSIONS
-- ────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "moddatetime";    -- auto-update updated_at

-- Immutable helper: extract initials from a full name (e.g. "Sarah Chen" → "SC")
-- Must be IMMUTABLE so it can be used in GENERATED ALWAYS AS columns.
CREATE OR REPLACE FUNCTION immutable_initials(full_name TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT UPPER(
    LEFT(full_name, 1) ||
    COALESCE(LEFT(SPLIT_PART(full_name, ' ', 2), 1), '')
  );
$$;

-- ────────────────────────────────────────────────────────────
-- 1. ENUM TYPES
-- ────────────────────────────────────────────────────────────
DO $$ BEGIN
  CREATE TYPE case_status AS ENUM (
    'New', 'Open', 'In Progress', 'Pending', 'Resolved', 'Closed'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE case_priority AS ENUM (
    'Critical', 'High', 'Normal', 'Low'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE case_category AS ENUM (
    'Billing', 'Technical', 'Account', 'Product', 'General'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE case_channel AS ENUM (
    'Email', 'Chat', 'Twitter', 'Facebook', 'Phone'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE support_plan AS ENUM (
    'Basic', 'Professional', 'Enterprise', 'Premium'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE agent_availability AS ENUM (
    'Available', 'Busy', 'Away', 'Offline'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE comment_type AS ENUM (
    'internal_note', 'customer_reply', 'agent_reply', 'system'
  );
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;


-- ════════════════════════════════════════════════════════════
-- TABLE 1: customers
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS customers (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  customer_code   TEXT NOT NULL UNIQUE,                     -- e.g. CUST-001
  name            TEXT NOT NULL,
  email           TEXT NOT NULL,
  phone           TEXT,
  company         TEXT,
  plan            support_plan NOT NULL DEFAULT 'Basic',
  avatar_initials TEXT GENERATED ALWAYS AS ( immutable_initials(name) ) STORED,
  metadata        JSONB DEFAULT '{}',                       -- flexible extra fields
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE customers IS 'Customer profiles with support plan entitlements';

-- Auto-update updated_at
CREATE OR REPLACE TRIGGER customers_updated_at
  BEFORE UPDATE ON customers
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 2: agents
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS agents (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  agent_code      TEXT NOT NULL UNIQUE,                     -- e.g. AGT-001
  auth_user_id    UUID REFERENCES auth.users(id),           -- links to Supabase Auth
  name            TEXT NOT NULL,
  email           TEXT NOT NULL UNIQUE,
  role            TEXT NOT NULL DEFAULT 'Agent',             -- Senior Agent, Team Lead, Junior Agent
  team            TEXT NOT NULL DEFAULT 'General Support',   -- Tech Support, Finance Team, etc.
  skills          TEXT[] NOT NULL DEFAULT '{}',              -- skill tags for routing
  max_load        INT NOT NULL DEFAULT 12,                  -- max concurrent open cases
  availability    agent_availability NOT NULL DEFAULT 'Available',
  avatar_initials TEXT GENERATED ALWAYS AS ( immutable_initials(name) ) STORED,
  metadata        JSONB DEFAULT '{}',
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE agents IS 'Support agents with skills, team assignment, and availability';

CREATE OR REPLACE TRIGGER agents_updated_at
  BEFORE UPDATE ON agents
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 3: sla_policies
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS sla_policies (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  name                TEXT NOT NULL UNIQUE,                 -- e.g. 'Critical SLA'
  priority            case_priority NOT NULL UNIQUE,
  response_time_hrs   NUMERIC(6,2) NOT NULL,                -- first response target (hours)
  resolve_time_hrs    NUMERIC(6,2) NOT NULL,                -- full resolution target (hours)
  warning_threshold   NUMERIC(3,2) NOT NULL DEFAULT 0.25,   -- % remaining to trigger warning
  description         TEXT,
  is_active           BOOLEAN NOT NULL DEFAULT TRUE,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE sla_policies IS 'SLA tiers defining response/resolution targets per priority level';

CREATE OR REPLACE TRIGGER sla_policies_updated_at
  BEFORE UPDATE ON sla_policies
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 4: entitlements
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS entitlements (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  plan                support_plan NOT NULL UNIQUE,
  allowed_channels    case_channel[] NOT NULL,               -- which channels this plan allows
  monthly_case_limit  INT,                                   -- NULL = unlimited
  sla_response_hrs    NUMERIC(6,2) NOT NULL,                 -- plan-level SLA override
  sla_resolve_hrs     NUMERIC(6,2) NOT NULL,
  has_dedicated_agent BOOLEAN NOT NULL DEFAULT FALSE,
  has_phone_support   BOOLEAN NOT NULL DEFAULT FALSE,
  has_24x7_support    BOOLEAN NOT NULL DEFAULT FALSE,
  description         TEXT,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE entitlements IS 'Support plan definitions with channel access, case limits, and SLA terms';

CREATE OR REPLACE TRIGGER entitlements_updated_at
  BEFORE UPDATE ON entitlements
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 5: cases  (the core table)
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS cases (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  case_number         TEXT NOT NULL UNIQUE,                  -- CS-2026-XXXX
  title               TEXT NOT NULL,
  description         TEXT,

  -- Relationships
  customer_id         UUID NOT NULL REFERENCES customers(id) ON DELETE RESTRICT,
  assigned_agent_id   UUID REFERENCES agents(id) ON DELETE SET NULL,
  parent_case_id      UUID REFERENCES cases(id) ON DELETE SET NULL,  -- self-referencing hierarchy

  -- Classification
  status              case_status NOT NULL DEFAULT 'New',
  priority            case_priority NOT NULL DEFAULT 'Normal',
  category            case_category NOT NULL DEFAULT 'General',
  channel             case_channel NOT NULL DEFAULT 'Email',

  -- SLA timestamps
  sla_response_deadline  TIMESTAMPTZ,                       -- when first response is due
  sla_resolve_deadline   TIMESTAMPTZ,                       -- when resolution is due
  first_responded_at     TIMESTAMPTZ,                       -- when agent first responded
  resolved_at            TIMESTAMPTZ,                       -- when case was resolved
  closed_at              TIMESTAMPTZ,                       -- when case was closed

  -- SLA breach flags (populated by trigger — cannot use GENERATED because NOW() is volatile)
  is_sla_response_breached BOOLEAN NOT NULL DEFAULT FALSE,
  is_sla_resolve_breached  BOOLEAN NOT NULL DEFAULT FALSE,

  -- Routing
  routed_team         TEXT,                                  -- team the case was routed to
  routed_skill        TEXT,                                  -- skill tag used for routing
  escalated           BOOLEAN NOT NULL DEFAULT FALSE,

  -- Entitlement snapshot
  customer_plan       support_plan,                          -- snapshot at creation time

  tags                TEXT[] DEFAULT '{}',
  metadata            JSONB DEFAULT '{}',
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE cases IS 'Core case table with status, SLA tracking, hierarchy, and routing info';

CREATE OR REPLACE TRIGGER cases_updated_at
  BEFORE UPDATE ON cases
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);

-- Trigger: recompute SLA breach flags on every INSERT/UPDATE
-- This replaces the GENERATED ALWAYS AS columns because NOW() is volatile.
CREATE OR REPLACE FUNCTION trg_compute_sla_breach()
RETURNS TRIGGER AS $$
BEGIN
  -- Response breach: did we respond in time?
  NEW.is_sla_response_breached := CASE
    WHEN NEW.first_responded_at IS NOT NULL
      THEN NEW.first_responded_at > NEW.sla_response_deadline
    WHEN NEW.sla_response_deadline IS NOT NULL
      THEN NOW() > NEW.sla_response_deadline
    ELSE FALSE
  END;

  -- Resolution breach: did we resolve in time?
  NEW.is_sla_resolve_breached := CASE
    WHEN NEW.resolved_at IS NOT NULL
      THEN NEW.resolved_at > NEW.sla_resolve_deadline
    WHEN NEW.sla_resolve_deadline IS NOT NULL
      THEN NOW() > NEW.sla_resolve_deadline
    ELSE FALSE
  END;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_cases_sla_breach
  BEFORE INSERT OR UPDATE ON cases
  FOR EACH ROW EXECUTE FUNCTION trg_compute_sla_breach();


-- ════════════════════════════════════════════════════════════
-- TABLE 6: case_queues (routing rules)
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS case_queues (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  name                TEXT NOT NULL,                         -- e.g. 'Tech Support Queue'
  description         TEXT,

  -- Matching rules (a case matches this queue if ALL non-null fields match)
  match_category      case_category,
  match_priority      case_priority,
  match_channel       case_channel,
  match_plan          support_plan,

  -- Routing target
  target_team         TEXT NOT NULL,                          -- team name to route to
  target_skill        TEXT NOT NULL,                          -- required agent skill
  priority_order      INT NOT NULL DEFAULT 0,                 -- lower = higher priority rule
  auto_assign         BOOLEAN NOT NULL DEFAULT TRUE,          -- auto-pick agent vs manual
  is_active           BOOLEAN NOT NULL DEFAULT TRUE,

  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE case_queues IS 'Routing rules that map case attributes to teams/skills for auto-assignment';

CREATE OR REPLACE TRIGGER case_queues_updated_at
  BEFORE UPDATE ON case_queues
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 7: case_comments
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS case_comments (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  case_id             UUID NOT NULL REFERENCES cases(id) ON DELETE CASCADE,
  author_agent_id     UUID REFERENCES agents(id) ON DELETE SET NULL,
  author_customer_id  UUID REFERENCES customers(id) ON DELETE SET NULL,
  comment_type        comment_type NOT NULL DEFAULT 'internal_note',
  body                TEXT NOT NULL,
  is_public           BOOLEAN NOT NULL DEFAULT FALSE,        -- visible to customer?
  attachments         JSONB DEFAULT '[]',                     -- [{name, url, size}]
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- At least one author must be set
  CONSTRAINT comment_has_author CHECK (
    author_agent_id IS NOT NULL OR author_customer_id IS NOT NULL
  )
);

COMMENT ON TABLE case_comments IS 'Internal notes and customer replies on cases';

CREATE OR REPLACE TRIGGER case_comments_updated_at
  BEFORE UPDATE ON case_comments
  FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);


-- ════════════════════════════════════════════════════════════
-- TABLE 8: case_history (audit trail)
-- ════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS case_history (
  id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  case_id             UUID NOT NULL REFERENCES cases(id) ON DELETE CASCADE,
  performed_by        UUID REFERENCES agents(id) ON DELETE SET NULL,
  action              TEXT NOT NULL,                          -- 'status_change', 'assigned', 'priority_change', etc.
  field_changed       TEXT,                                   -- which field changed
  old_value           TEXT,
  new_value           TEXT,
  description         TEXT,                                   -- human-readable summary
  metadata            JSONB DEFAULT '{}',
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
  -- No updated_at: audit records are immutable
);

COMMENT ON TABLE case_history IS 'Immutable audit trail of every change made to a case';


-- ════════════════════════════════════════════════════════════
-- INDEXES FOR PERFORMANCE
-- ════════════════════════════════════════════════════════════

-- cases: high-traffic query patterns
CREATE INDEX IF NOT EXISTS idx_cases_status          ON cases (status);
CREATE INDEX IF NOT EXISTS idx_cases_priority        ON cases (priority);
CREATE INDEX IF NOT EXISTS idx_cases_category        ON cases (category);
CREATE INDEX IF NOT EXISTS idx_cases_channel         ON cases (channel);
CREATE INDEX IF NOT EXISTS idx_cases_customer_id     ON cases (customer_id);
CREATE INDEX IF NOT EXISTS idx_cases_assigned_agent  ON cases (assigned_agent_id);
CREATE INDEX IF NOT EXISTS idx_cases_parent          ON cases (parent_case_id);
CREATE INDEX IF NOT EXISTS idx_cases_created_at      ON cases (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_cases_sla_resolve     ON cases (sla_resolve_deadline) WHERE status NOT IN ('Resolved', 'Closed');
CREATE INDEX IF NOT EXISTS idx_cases_sla_response    ON cases (sla_response_deadline) WHERE first_responded_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_cases_breached        ON cases (is_sla_resolve_breached) WHERE is_sla_resolve_breached = TRUE;

-- Composite indexes for common filter combinations
CREATE INDEX IF NOT EXISTS idx_cases_status_priority ON cases (status, priority);
CREATE INDEX IF NOT EXISTS idx_cases_agent_status    ON cases (assigned_agent_id, status);
CREATE INDEX IF NOT EXISTS idx_cases_customer_status ON cases (customer_id, status);

-- case_comments: lookup by case
CREATE INDEX IF NOT EXISTS idx_comments_case_id      ON case_comments (case_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_comments_agent        ON case_comments (author_agent_id);

-- case_history: audit lookups
CREATE INDEX IF NOT EXISTS idx_history_case_id       ON case_history (case_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_history_agent         ON case_history (performed_by);
CREATE INDEX IF NOT EXISTS idx_history_action        ON case_history (action);

-- agents: skill-based routing lookup
CREATE INDEX IF NOT EXISTS idx_agents_skills         ON agents USING GIN (skills);
CREATE INDEX IF NOT EXISTS idx_agents_team           ON agents (team);
CREATE INDEX IF NOT EXISTS idx_agents_availability   ON agents (availability);

-- case_queues: rule matching
CREATE INDEX IF NOT EXISTS idx_queues_category       ON case_queues (match_category);
CREATE INDEX IF NOT EXISTS idx_queues_priority_order ON case_queues (priority_order);


-- ════════════════════════════════════════════════════════════
-- VIEWS (useful query helpers)
-- ════════════════════════════════════════════════════════════

-- Agent workload summary
CREATE OR REPLACE VIEW v_agent_workload AS
SELECT
  a.id,
  a.agent_code,
  a.name,
  a.team,
  a.max_load,
  a.availability,
  COUNT(c.id) FILTER (WHERE c.status NOT IN ('Resolved', 'Closed'))  AS open_cases,
  COUNT(c.id) FILTER (WHERE c.status NOT IN ('Resolved', 'Closed')
                         AND c.sla_resolve_deadline IS NOT NULL
                         AND NOW() > c.sla_resolve_deadline)         AS breached_cases,
  a.max_load - COUNT(c.id) FILTER (WHERE c.status NOT IN ('Resolved', 'Closed')) AS remaining_capacity
FROM agents a
LEFT JOIN cases c ON c.assigned_agent_id = a.id
GROUP BY a.id;

-- SLA breach overview
CREATE OR REPLACE VIEW v_sla_overview AS
SELECT
  c.id,
  c.case_number,
  c.title,
  c.priority,
  c.status,
  c.sla_response_deadline,
  c.sla_resolve_deadline,
  c.first_responded_at,
  c.resolved_at,
  -- Live breach computation (not relying on stored column, which only updates on row write)
  CASE
    WHEN c.first_responded_at IS NOT NULL THEN c.first_responded_at > c.sla_response_deadline
    WHEN c.sla_response_deadline IS NOT NULL THEN NOW() > c.sla_response_deadline
    ELSE FALSE
  END AS is_sla_response_breached,
  CASE
    WHEN c.resolved_at IS NOT NULL THEN c.resolved_at > c.sla_resolve_deadline
    WHEN c.sla_resolve_deadline IS NOT NULL THEN NOW() > c.sla_resolve_deadline
    ELSE FALSE
  END AS is_sla_resolve_breached,
  a.name AS agent_name,
  cu.name AS customer_name,
  CASE
    WHEN c.status IN ('Resolved', 'Closed') THEN 'completed'
    WHEN c.sla_resolve_deadline IS NOT NULL AND c.resolved_at IS NULL AND NOW() > c.sla_resolve_deadline
      THEN 'breached'
    WHEN c.sla_resolve_deadline IS NOT NULL AND c.resolved_at IS NULL
     AND (c.sla_resolve_deadline - NOW()) < (c.sla_resolve_deadline - c.created_at) * 0.25
      THEN 'at_risk'
    ELSE 'on_track'
  END AS sla_health
FROM cases c
LEFT JOIN agents a ON a.id = c.assigned_agent_id
LEFT JOIN customers cu ON cu.id = c.customer_id;

-- Case hierarchy view
CREATE OR REPLACE VIEW v_case_hierarchy AS
SELECT
  p.id         AS parent_id,
  p.case_number AS parent_case_number,
  p.title       AS parent_title,
  p.status      AS parent_status,
  ch.id         AS child_id,
  ch.case_number AS child_case_number,
  ch.title       AS child_title,
  ch.status      AS child_status,
  (SELECT COUNT(*) FROM cases x WHERE x.parent_case_id = p.id) AS child_count
FROM cases p
LEFT JOIN cases ch ON ch.parent_case_id = p.id
WHERE p.parent_case_id IS NULL;

-- Customer entitlement usage
CREATE OR REPLACE VIEW v_customer_entitlement_usage AS
SELECT
  cu.id,
  cu.customer_code,
  cu.name,
  cu.plan,
  e.monthly_case_limit,
  e.allowed_channels,
  e.has_dedicated_agent,
  e.has_phone_support,
  COUNT(c.id) FILTER (
    WHERE c.created_at >= DATE_TRUNC('month', NOW())
  ) AS cases_this_month,
  CASE
    WHEN e.monthly_case_limit IS NULL THEN 'unlimited'
    WHEN COUNT(c.id) FILTER (WHERE c.created_at >= DATE_TRUNC('month', NOW())) >= e.monthly_case_limit
    THEN 'limit_reached'
    WHEN COUNT(c.id) FILTER (WHERE c.created_at >= DATE_TRUNC('month', NOW())) >= e.monthly_case_limit - 1
    THEN 'last_case'
    ELSE 'within_limit'
  END AS usage_status
FROM customers cu
LEFT JOIN entitlements e ON e.plan = cu.plan
LEFT JOIN cases c ON c.customer_id = cu.id
GROUP BY cu.id, e.monthly_case_limit, e.allowed_channels, e.has_dedicated_agent, e.has_phone_support;


-- ════════════════════════════════════════════════════════════
-- FUNCTIONS
-- ════════════════════════════════════════════════════════════

-- Generate next case number
CREATE OR REPLACE FUNCTION generate_case_number()
RETURNS TEXT AS $$
DECLARE
  next_seq INT;
BEGIN
  SELECT COALESCE(
    MAX(CAST(SPLIT_PART(case_number, '-', 3) AS INT)), 1000
  ) + 1
  INTO next_seq
  FROM cases;

  RETURN 'CS-' || EXTRACT(YEAR FROM NOW())::TEXT || '-' || LPAD(next_seq::TEXT, 4, '0');
END;
$$ LANGUAGE plpgsql;

-- Auto-route a case to the best available agent
CREATE OR REPLACE FUNCTION auto_route_case(
  p_category case_category,
  p_priority case_priority
)
RETURNS TABLE(agent_id UUID, agent_name TEXT, team TEXT, skill TEXT) AS $$
DECLARE
  v_skill TEXT;
  v_is_critical BOOLEAN;
BEGIN
  -- Map category to skill
  v_skill := CASE p_category
    WHEN 'Billing'   THEN 'billing'
    WHEN 'Technical'  THEN 'tech'
    WHEN 'Account'    THEN 'account'
    WHEN 'Product'    THEN 'product'
    ELSE 'general'
  END;

  v_is_critical := p_priority IN ('Critical', 'High');

  RETURN QUERY
  SELECT
    a.id,
    a.name,
    a.team,
    v_skill
  FROM agents a
  LEFT JOIN (
    SELECT assigned_agent_id, COUNT(*) AS open_count
    FROM cases
    WHERE status NOT IN ('Resolved', 'Closed')
    GROUP BY assigned_agent_id
  ) load ON load.assigned_agent_id = a.id
  WHERE a.availability = 'Available'
    AND (v_skill = ANY(a.skills) OR 'escalation' = ANY(a.skills))
    AND (NOT v_is_critical OR a.role != 'Junior Agent')
  ORDER BY COALESCE(load.open_count, 0) ASC
  LIMIT 1;
END;
$$ LANGUAGE plpgsql;

-- Check entitlement before case creation
CREATE OR REPLACE FUNCTION check_entitlement(p_customer_id UUID, p_channel case_channel)
RETURNS TABLE(
  allowed BOOLEAN,
  cases_used INT,
  case_limit INT,
  plan_name support_plan,
  channel_allowed BOOLEAN,
  message TEXT
) AS $$
DECLARE
  v_customer customers%ROWTYPE;
  v_entitlement entitlements%ROWTYPE;
  v_cases_used INT;
BEGIN
  SELECT * INTO v_customer FROM customers WHERE id = p_customer_id;
  IF NOT FOUND THEN
    RETURN QUERY SELECT FALSE, 0, 0, 'Basic'::support_plan, FALSE, 'Customer not found';
    RETURN;
  END IF;

  SELECT * INTO v_entitlement FROM entitlements WHERE plan = v_customer.plan;

  SELECT COUNT(*) INTO v_cases_used
  FROM cases
  WHERE customer_id = p_customer_id
    AND created_at >= DATE_TRUNC('month', NOW());

  RETURN QUERY SELECT
    -- allowed
    (v_entitlement.monthly_case_limit IS NULL OR v_cases_used < v_entitlement.monthly_case_limit)
      AND (p_channel = ANY(v_entitlement.allowed_channels)),
    -- cases_used
    v_cases_used,
    -- case_limit
    COALESCE(v_entitlement.monthly_case_limit, 999),
    -- plan_name
    v_customer.plan,
    -- channel_allowed
    p_channel = ANY(v_entitlement.allowed_channels),
    -- message
    CASE
      WHEN NOT (p_channel = ANY(v_entitlement.allowed_channels))
        THEN 'Channel not available on ' || v_customer.plan::TEXT || ' plan'
      WHEN v_entitlement.monthly_case_limit IS NOT NULL AND v_cases_used >= v_entitlement.monthly_case_limit
        THEN 'Monthly case limit reached (' || v_cases_used || '/' || v_entitlement.monthly_case_limit || ')'
      WHEN v_entitlement.monthly_case_limit IS NOT NULL AND v_cases_used >= v_entitlement.monthly_case_limit - 1
        THEN 'Warning: last case available this month'
      ELSE 'OK'
    END;
END;
$$ LANGUAGE plpgsql;


-- ════════════════════════════════════════════════════════════
-- TRIGGER: auto-log status changes to case_history
-- ════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION trg_case_history_on_update()
RETURNS TRIGGER AS $$
BEGIN
  -- Status change
  IF OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO case_history (case_id, action, field_changed, old_value, new_value, description)
    VALUES (NEW.id, 'status_change', 'status', OLD.status::TEXT, NEW.status::TEXT,
            'Status changed from ' || OLD.status::TEXT || ' to ' || NEW.status::TEXT);
  END IF;

  -- Priority change
  IF OLD.priority IS DISTINCT FROM NEW.priority THEN
    INSERT INTO case_history (case_id, action, field_changed, old_value, new_value, description)
    VALUES (NEW.id, 'priority_change', 'priority', OLD.priority::TEXT, NEW.priority::TEXT,
            'Priority changed from ' || OLD.priority::TEXT || ' to ' || NEW.priority::TEXT);
  END IF;

  -- Assignment change
  IF OLD.assigned_agent_id IS DISTINCT FROM NEW.assigned_agent_id THEN
    INSERT INTO case_history (case_id, action, field_changed, old_value, new_value, description)
    VALUES (NEW.id, 'assignment_change', 'assigned_agent_id',
            OLD.assigned_agent_id::TEXT, NEW.assigned_agent_id::TEXT,
            'Case reassigned');
  END IF;

  -- Escalation
  IF OLD.escalated IS DISTINCT FROM NEW.escalated AND NEW.escalated = TRUE THEN
    INSERT INTO case_history (case_id, action, field_changed, old_value, new_value, description)
    VALUES (NEW.id, 'escalated', 'escalated', 'false', 'true', 'Case escalated');
  END IF;

  -- Resolution
  IF OLD.resolved_at IS NULL AND NEW.resolved_at IS NOT NULL THEN
    INSERT INTO case_history (case_id, action, field_changed, old_value, new_value, description)
    VALUES (NEW.id, 'resolved', 'resolved_at', NULL, NEW.resolved_at::TEXT, 'Case resolved');
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_cases_audit
  AFTER UPDATE ON cases
  FOR EACH ROW EXECUTE FUNCTION trg_case_history_on_update();

-- Auto-log case creation
CREATE OR REPLACE FUNCTION trg_case_history_on_insert()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO case_history (case_id, action, description)
  VALUES (NEW.id, 'created', 'Case created via ' || NEW.channel::TEXT || ' channel');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_cases_created
  AFTER INSERT ON cases
  FOR EACH ROW EXECUTE FUNCTION trg_case_history_on_insert();


-- ════════════════════════════════════════════════════════════
-- ROW LEVEL SECURITY (RLS) POLICIES
-- ════════════════════════════════════════════════════════════

-- Enable RLS on all tables
ALTER TABLE customers     ENABLE ROW LEVEL SECURITY;
ALTER TABLE agents        ENABLE ROW LEVEL SECURITY;
ALTER TABLE cases         ENABLE ROW LEVEL SECURITY;
ALTER TABLE case_comments ENABLE ROW LEVEL SECURITY;
ALTER TABLE case_history  ENABLE ROW LEVEL SECURITY;
ALTER TABLE sla_policies  ENABLE ROW LEVEL SECURITY;
ALTER TABLE entitlements  ENABLE ROW LEVEL SECURITY;
ALTER TABLE case_queues   ENABLE ROW LEVEL SECURITY;

-- ── AGENTS: can see all agents, update only their own profile ──
CREATE POLICY agents_select_all ON agents
  FOR SELECT USING (TRUE);

CREATE POLICY agents_update_own ON agents
  FOR UPDATE USING (auth_user_id = auth.uid());

-- ── CUSTOMERS: agents can see all customers ──
CREATE POLICY customers_select_all ON customers
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY customers_insert ON customers
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY customers_update ON customers
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

-- ── CASES: agents see all; can update cases assigned to them or unassigned ──
CREATE POLICY cases_select_all ON cases
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY cases_insert ON cases
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY cases_update ON cases
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM agents
      WHERE auth_user_id = auth.uid()
        AND (
          -- Own cases or team leads/seniors can update any
          agents.id = cases.assigned_agent_id
          OR agents.role IN ('Team Lead', 'Senior Agent')
          OR cases.assigned_agent_id IS NULL
        )
    )
  );

-- ── CASE_COMMENTS: agents see all comments on accessible cases ──
CREATE POLICY comments_select ON case_comments
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY comments_insert ON case_comments
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

CREATE POLICY comments_update_own ON case_comments
  FOR UPDATE USING (
    author_agent_id = (SELECT id FROM agents WHERE auth_user_id = auth.uid())
  );

-- ── CASE_HISTORY: read-only for all agents ──
CREATE POLICY history_select ON case_history
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM agents WHERE auth_user_id = auth.uid())
  );

-- No INSERT/UPDATE/DELETE policies — only triggers write to this table

-- ── SLA_POLICIES: read-only for all, writable by leads ──
CREATE POLICY sla_select ON sla_policies
  FOR SELECT USING (TRUE);

CREATE POLICY sla_manage ON sla_policies
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM agents
      WHERE auth_user_id = auth.uid()
        AND role IN ('Team Lead', 'Senior Agent')
    )
  );

-- ── ENTITLEMENTS: read-only for all agents ──
CREATE POLICY entitlements_select ON entitlements
  FOR SELECT USING (TRUE);

CREATE POLICY entitlements_manage ON entitlements
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM agents
      WHERE auth_user_id = auth.uid()
        AND role = 'Team Lead'
    )
  );

-- ── CASE_QUEUES: readable by all, manageable by leads ──
CREATE POLICY queues_select ON case_queues
  FOR SELECT USING (TRUE);

CREATE POLICY queues_manage ON case_queues
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM agents
      WHERE auth_user_id = auth.uid()
        AND role = 'Team Lead'
    )
  );


-- ════════════════════════════════════════════════════════════
-- SAMPLE DATA
-- ════════════════════════════════════════════════════════════

-- ── SLA Policies ──
INSERT INTO sla_policies (name, priority, response_time_hrs, resolve_time_hrs, description) VALUES
  ('Critical SLA', 'Critical',  1,   4, 'Critical priority — 1hr response, 4hr resolution'),
  ('High SLA',     'High',      4,  24, 'High priority — 4hr response, 24hr resolution'),
  ('Normal SLA',   'Normal',     8,  48, 'Normal priority — 8hr response, 48hr resolution'),
  ('Low SLA',      'Low',       24,  72, 'Low priority — 24hr response, 72hr resolution');

-- ── Entitlements ──
INSERT INTO entitlements (plan, allowed_channels, monthly_case_limit, sla_response_hrs, sla_resolve_hrs, has_dedicated_agent, has_phone_support, has_24x7_support, description) VALUES
  ('Basic',        ARRAY['Email']::case_channel[],                                 5,  48,  72, FALSE, FALSE, FALSE, 'Email only, 5 cases/month, 48hr SLA'),
  ('Professional', ARRAY['Email','Chat']::case_channel[],                         20,  24,  48, FALSE, FALSE, FALSE, 'Email + Chat, 20 cases/month, 24hr SLA'),
  ('Enterprise',   ARRAY['Email','Chat','Twitter','Facebook']::case_channel[],  NULL,   4,   8, TRUE,  FALSE, FALSE, 'All channels, unlimited, 4hr SLA, dedicated agent'),
  ('Premium',      ARRAY['Email','Chat','Twitter','Facebook','Phone']::case_channel[], NULL, 1, 4, TRUE, TRUE, TRUE, 'All channels, unlimited, 1hr SLA, 24/7 phone support');

-- ── Customers ──
INSERT INTO customers (customer_code, name, email, phone, company, plan) VALUES
  ('CUST-001', 'John Mitchell',    'john@acme.com',         '+1-555-0101', 'Acme Corporation',      'Premium'),
  ('CUST-002', 'Lisa Chang',       'lisa@techstart.com',    '+1-555-0102', 'TechStart Inc',         'Enterprise'),
  ('CUST-003', 'Mark Robertson',   'mark@globalretail.com', '+1-555-0103', 'Global Retail LLC',     'Professional'),
  ('CUST-004', 'Anna Kowalski',    'anna@homeoffice.com',   '+1-555-0104', 'HomeOffice Solutions',  'Basic'),
  ('CUST-005', 'Raj Patel',        'raj@dataflow.com',      '+1-555-0105', 'DataFlow Systems',      'Enterprise');

-- ── Agents ──
INSERT INTO agents (agent_code, name, email, role, team, skills, max_load, availability) VALUES
  ('AGT-001', 'Sarah Chen',    'sarah.chen@caseflow.io',    'Senior Agent',  'Tech Support',     ARRAY['tech','escalation'],          10, 'Available'),
  ('AGT-002', 'James Wilson',  'james.wilson@caseflow.io',  'Agent',         'Finance Team',     ARRAY['billing','account'],          12, 'Available'),
  ('AGT-003', 'Maria Garcia',  'maria.garcia@caseflow.io',  'Agent',         'Tech Support',     ARRAY['tech','product'],             12, 'Available'),
  ('AGT-004', 'David Kim',     'david.kim@caseflow.io',     'Team Lead',     'Tech Support',     ARRAY['tech','billing','escalation'], 8, 'Available'),
  ('AGT-005', 'Emily Brown',   'emily.brown@caseflow.io',   'Agent',         'General Support',  ARRAY['general','account'],          12, 'Available'),
  ('AGT-006', 'Robert Taylor', 'robert.taylor@caseflow.io', 'Junior Agent',  'General Support',  ARRAY['general','product'],          15, 'Available');

-- ── Routing Queues ──
INSERT INTO case_queues (name, match_category, match_priority, target_team, target_skill, priority_order, description) VALUES
  ('Critical Escalation',   NULL,        'Critical', 'Tech Support',     'escalation', 1, 'All critical cases go to escalation-skilled agents'),
  ('Tech Support Queue',    'Technical', NULL,       'Tech Support',     'tech',       10, 'Technical issues to Tech Support team'),
  ('Billing Queue',         'Billing',   NULL,       'Finance Team',     'billing',    10, 'Billing issues to Finance team'),
  ('Account Queue',         'Account',   NULL,       'Finance Team',     'account',    10, 'Account issues to Finance team'),
  ('Product Queue',         'Product',   NULL,       'General Support',  'product',    10, 'Product issues to General Support'),
  ('General Queue',         'General',   NULL,       'General Support',  'general',    99, 'Catch-all for general inquiries');

-- ── Cases ──
-- Use a DO block so we can reference customer/agent UUIDs by code
DO $$
DECLARE
  -- Customer IDs
  cust1 UUID; cust2 UUID; cust3 UUID; cust4 UUID; cust5 UUID;
  -- Agent IDs
  agt1 UUID; agt2 UUID; agt3 UUID; agt4 UUID; agt5 UUID; agt6 UUID;
  -- Parent case IDs (for hierarchy)
  case1_id UUID; case8_id UUID;
  -- Timestamps
  now_ts TIMESTAMPTZ := NOW();
BEGIN
  -- Resolve customer IDs
  SELECT id INTO cust1 FROM customers WHERE customer_code = 'CUST-001';
  SELECT id INTO cust2 FROM customers WHERE customer_code = 'CUST-002';
  SELECT id INTO cust3 FROM customers WHERE customer_code = 'CUST-003';
  SELECT id INTO cust4 FROM customers WHERE customer_code = 'CUST-004';
  SELECT id INTO cust5 FROM customers WHERE customer_code = 'CUST-005';

  -- Resolve agent IDs
  SELECT id INTO agt1 FROM agents WHERE agent_code = 'AGT-001';
  SELECT id INTO agt2 FROM agents WHERE agent_code = 'AGT-002';
  SELECT id INTO agt3 FROM agents WHERE agent_code = 'AGT-003';
  SELECT id INTO agt4 FROM agents WHERE agent_code = 'AGT-004';
  SELECT id INTO agt5 FROM agents WHERE agent_code = 'AGT-005';
  SELECT id INTO agt6 FROM agents WHERE agent_code = 'AGT-006';

  -- ── CASE 1 (Parent): Server outage ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1001', 'Server outage affecting production',
    'Multiple production servers are reporting 503 errors. Customer reports complete service disruption since 9:00 AM.',
    cust1, agt1, 'In Progress', 'Critical', 'Technical', 'Email',
    now_ts - INTERVAL '2 hours', now_ts + INTERVAL '30 minutes',
    now_ts - INTERVAL '2.5 hours', 'Premium', 'Tech Support', 'tech', now_ts - INTERVAL '3 hours')
  RETURNING id INTO case1_id;

  -- ── CASE 2 (Child of 1): Database replication lag ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, parent_case_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1002', 'Database replication lag',
    'Replication lag between primary and read replicas exceeding 30 seconds. Linked to main server outage.',
    cust1, agt3, case1_id, 'In Progress', 'High', 'Technical', 'Chat',
    now_ts + INTERVAL '2 hours', now_ts + INTERVAL '10 hours',
    now_ts - INTERVAL '1.5 hours', 'Premium', 'Tech Support', 'tech', now_ts - INTERVAL '2 hours');

  -- ── CASE 3 (Child of 1): Monitoring alerts ──
  INSERT INTO cases (case_number, title, description, customer_id, parent_case_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1003', 'Monitoring alerts configuration',
    'Monitoring system needs reconfiguration after the outage. Alert thresholds to be reviewed.',
    cust1, case1_id, 'New', 'Normal', 'Technical', 'Email',
    now_ts + INTERVAL '7 hours', now_ts + INTERVAL '47 hours',
    'Premium', 'Tech Support', 'tech', now_ts - INTERVAL '1 hour');

  -- ── CASE 4: Invoice discrepancy (SLA BREACHED) ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1004', 'Invoice discrepancy Q4',
    'Customer reports overcharge of $2,340 on Q4 invoice. Requires immediate review by finance team.',
    cust2, agt4, 'Open', 'High', 'Billing', 'Email',
    now_ts - INTERVAL '1 hour', now_ts - INTERVAL '2 hours',
    now_ts - INTERVAL '5 hours', 'Enterprise', 'Finance Team', 'billing', now_ts - INTERVAL '6 hours');

  -- ── CASE 5: Account access ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1005', 'Account access permissions',
    'New team member needs admin access to dashboard. SSO integration also needs verification.',
    cust2, agt2, 'Pending', 'Normal', 'Account', 'Chat',
    now_ts + INTERVAL '6 hours', now_ts + INTERVAL '38 hours',
    now_ts - INTERVAL '8 hours', 'Enterprise', 'Finance Team', 'account', now_ts - INTERVAL '10 hours');

  -- ── CASE 6: Product feature request ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1006', 'Product feature request - bulk export',
    'Customer requests ability to bulk export reports in CSV format from the analytics dashboard.',
    cust3, agt6, 'New', 'Low', 'Product', 'Facebook',
    now_ts + INTERVAL '23.5 hours', now_ts + INTERVAL '71.5 hours',
    'Professional', 'General Support', 'product', now_ts - INTERVAL '30 minutes');

  -- ── CASE 7: Billing cycle change ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1007', 'Billing cycle change request',
    'Customer wants to switch from monthly to annual billing. Requires pro-rata calculation.',
    cust3, agt2, 'In Progress', 'Normal', 'Billing', 'Email',
    now_ts + INTERVAL '1 hour', now_ts + INTERVAL '20 hours',
    now_ts - INTERVAL '3 hours', 'Professional', 'Finance Team', 'billing', now_ts - INTERVAL '5 hours');

  -- ── CASE 8 (Parent): API integration failure ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1008', 'API integration failure',
    'REST API returning 500 errors on /v2/data endpoint. Customer integration pipeline is blocked.',
    cust5, agt1, 'In Progress', 'High', 'Technical', 'Twitter',
    now_ts + INTERVAL '1 hour', now_ts + INTERVAL '21 hours',
    now_ts - INTERVAL '2 hours', 'Enterprise', 'Tech Support', 'tech', now_ts - INTERVAL '3 hours')
  RETURNING id INTO case8_id;

  -- ── CASE 9 (Child of 8): Endpoint auth issue ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, parent_case_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, resolved_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1009', 'Endpoint authentication issue',
    'OAuth token refresh failing intermittently on /v2/auth/token endpoint.',
    cust5, agt3, case8_id, 'Resolved', 'Normal', 'Technical', 'Email',
    now_ts - INTERVAL '16 hours', now_ts + INTERVAL '24 hours',
    now_ts - INTERVAL '22 hours', now_ts - INTERVAL '14 hours',
    'Enterprise', 'Tech Support', 'tech', now_ts - INTERVAL '24 hours');

  -- ── CASE 10 (Child of 8): Rate limiting errors ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, parent_case_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1010', 'Rate limiting errors',
    'Customer receiving 429 errors despite being under documented rate limits.',
    cust5, agt1, case8_id, 'In Progress', 'High', 'Technical', 'Chat',
    now_ts + INTERVAL '18 minutes', now_ts + INTERVAL '15 hours',
    now_ts - INTERVAL '1.5 hours', 'Enterprise', 'Tech Support', 'tech', now_ts - INTERVAL '2 hours');

  -- ── CASE 11 (Child of 8): API docs update ──
  INSERT INTO cases (case_number, title, description, customer_id, parent_case_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1011', 'API documentation update needed',
    'v2 API documentation has incorrect request/response examples for several endpoints.',
    cust5, case8_id, 'New', 'Low', 'Account', 'Email',
    now_ts + INTERVAL '23.5 hours', now_ts + INTERVAL '71.5 hours',
    'Enterprise', 'Finance Team', 'account', now_ts - INTERVAL '30 minutes');

  -- ── CASE 12: General pricing inquiry (Closed) ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, resolved_at, closed_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1012', 'General inquiry - pricing tiers',
    'Customer inquired about pricing differences between Professional and Enterprise plans.',
    cust4, agt5, 'Closed', 'Low', 'General', 'Email',
    now_ts - INTERVAL '40 hours', now_ts - INTERVAL '24 hours',
    now_ts - INTERVAL '46 hours', now_ts - INTERVAL '28 hours', now_ts - INTERVAL '24 hours',
    'Basic', 'General Support', 'general', now_ts - INTERVAL '48 hours');

  -- ── CASE 13: Product compatibility ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1013', 'Product compatibility issue',
    'Widget component not rendering correctly in Safari 17. Works fine in Chrome and Firefox.',
    cust4, agt6, 'In Progress', 'Normal', 'Product', 'Chat',
    now_ts + INTERVAL '2 hours', now_ts + INTERVAL '30 hours',
    now_ts - INTERVAL '2 hours', 'Basic', 'General Support', 'product', now_ts - INTERVAL '4 hours');

  -- ── CASE 14: Refund request (Unassigned) ──
  INSERT INTO cases (case_number, title, description, customer_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1014', 'Refund request - overcharge',
    'Customer requesting refund of $450 for duplicate charge on March invoice.',
    cust1, 'New', 'High', 'Billing', 'Email',
    now_ts + INTERVAL '3.75 hours', now_ts + INTERVAL '23.75 hours',
    'Premium', 'Finance Team', 'billing', now_ts - INTERVAL '15 minutes');

  -- ── CASE 15: Critical security vulnerability ──
  INSERT INTO cases (case_number, title, description, customer_id, assigned_agent_id, status, priority, category, channel,
    sla_response_deadline, sla_resolve_deadline, first_responded_at, escalated, customer_plan, routed_team, routed_skill, created_at)
  VALUES ('CS-2026-1015', 'Critical security vulnerability',
    'Potential XSS vulnerability discovered in customer portal login page. Requires immediate patching.',
    cust2, agt4, 'Open', 'Critical', 'Technical', 'Twitter',
    now_ts - INTERVAL '30 minutes', now_ts + INTERVAL '2 hours',
    now_ts - INTERVAL '1.5 hours', TRUE,
    'Enterprise', 'Tech Support', 'escalation', now_ts - INTERVAL '2 hours');

  -- ── Sample Comments ──
  INSERT INTO case_comments (case_id, author_agent_id, comment_type, body, is_public) VALUES
    (case1_id, agt1, 'internal_note', 'Investigating root cause. Load balancer logs show spike at 08:45 AM. Engaging infrastructure team.', FALSE),
    (case1_id, agt1, 'agent_reply', 'We are actively investigating the server outage. Our infrastructure team has been engaged and we expect an update within 30 minutes.', TRUE),
    (case8_id, agt1, 'internal_note', 'API gateway logs confirm 500 errors originating from data service. Checking database connection pool.', FALSE);

END $$;


-- ════════════════════════════════════════════════════════════
-- VERIFICATION QUERIES (run after setup to confirm)
-- ════════════════════════════════════════════════════════════

-- Uncomment these to verify the setup:

-- SELECT 'customers' AS tbl, COUNT(*) FROM customers
-- UNION ALL SELECT 'agents', COUNT(*) FROM agents
-- UNION ALL SELECT 'cases', COUNT(*) FROM cases
-- UNION ALL SELECT 'sla_policies', COUNT(*) FROM sla_policies
-- UNION ALL SELECT 'entitlements', COUNT(*) FROM entitlements
-- UNION ALL SELECT 'case_queues', COUNT(*) FROM case_queues
-- UNION ALL SELECT 'case_comments', COUNT(*) FROM case_comments
-- UNION ALL SELECT 'case_history', COUNT(*) FROM case_history;

-- SELECT * FROM v_agent_workload;
-- SELECT * FROM v_sla_overview WHERE sla_health != 'completed';
-- SELECT * FROM v_customer_entitlement_usage;
-- SELECT * FROM v_case_hierarchy WHERE child_id IS NOT NULL;
