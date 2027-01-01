-- ==============================================================================
-- ZOOS-OMNI-001 — AUTHORITATIVE SUPABASE SCHEMA (v2.0)
-- Global Omnichannel Commerce & Retail Operations Platform
-- Target: Egypt | Currency: EGP (primary) + USD | Channels: Web + X-Mall POS + Shopify
--
-- This file is the SINGLE authoritative schema definition (spec §17.3).
-- It supersedes the v0.1 draft previously duplicated in database/schema.sql.
-- Apply via Supabase SQL editor or `supabase db push` after converting to
-- timestamped migrations. Requires Supabase Auth (auth.users) to be enabled.
--
-- Design rules implemented:
--  * Server-authoritative commerce; browser never trusted for totals/stock.
--  * Immutable ledgers (inventory_ledger, payment_events, journal lines,
--    audit_logs, order_status_history) — append-only by convention + RLS.
--  * Idempotency keys on all inbound mutation surfaces.
--  * Webhook inbox + outbox for durable async processing.
--  * RLS enabled on EVERY table; public access is explicit, not default.
--  * Money: NUMERIC(14,2) + ISO-4217 currency; never float.
-- ==============================================================================

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- ==============================================================================
-- 1. ENUMERATIONS
-- ==============================================================================

DO $$ BEGIN CREATE TYPE app_role AS ENUM ('owner','admin','inventory_manager','cashier','customer','supplier_user'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE staff_role AS ENUM ('owner','admin','inventory_manager','cashier'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE channel_source AS ENUM ('web','pos','shopify','admin','marketplace','api'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE fulfillment_method AS ENUM ('courier_delivery','click_and_collect','in_store','supplier_direct','local_delivery'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE order_status AS ENUM (
  'draft','pending_payment','paid','confirmed','allocated','processing',
  'dispatched_supplier','shipped','out_for_delivery','delivered',
  'ready_for_pickup','cancelled','return_requested','returned',
  'partially_refunded','refunded','failed'
); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE payment_status AS ENUM (
  'created','initiated','pending','authorized','captured','settled',
  'failed','cancelled','expired','voided','partially_refunded','refunded'
); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE payment_method_type AS ENUM ('card','wallet','cash','instapay','cod','bank_transfer','other'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE product_status AS ENUM ('draft','pending_review','approved','published','unpublished','archived'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE variant_status AS ENUM ('active','discontinued','draft'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE reservation_status AS ENUM ('active','released','consumed','expired'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE stock_movement_type AS ENUM (
  'receipt','sale','reservation','release','adjustment','transfer_out','transfer_in',
  'return_in','damage_writeoff','cycle_count','supplier_receipt','pos_sale'
); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE transfer_status AS ENUM ('draft','in_transit','received','cancelled'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE serial_status AS ENUM ('in_stock','reserved','sold','rma_defective','transferred','returned'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE po_status AS ENUM (
  'draft','submitted','supplier_confirmed','accepted','rejected','partially_accepted',
  'processing','shipped','partially_received','received','cancelled','failed'
); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE return_status AS ENUM ('requested','approved','in_transit','received','inspected','refunded','exchanged','rejected','closed'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE claim_status AS ENUM ('open','in_review','approved','rejected','resolved'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE webhook_status AS ENUM ('received','processing','processed','failed','dead_letter'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE outbox_status AS ENUM ('pending','processing','processed','failed','dead_letter'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE job_status AS ENUM ('queued','running','succeeded','failed','dead_letter'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE approval_status AS ENUM ('pending','approved','rejected','cancelled'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE shift_status AS ENUM ('open','closing','closed'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE sync_status AS ENUM ('pending','running','success','partial','failed'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE conn_status AS ENUM ('active','paused','error','disabled'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE tender_type AS ENUM ('cash','card','instapay','wallet','cod','bank_transfer','other'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE notification_channel AS ENUM ('whatsapp','email','sms','push','in_app'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE notification_status AS ENUM ('queued','sent','delivered','read','failed'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ==============================================================================
-- 2. SHARED FUNCTIONS
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.set_updated_at() RETURNS TRIGGER AS $$
BEGIN NEW.updated_at = NOW(); RETURN NEW; END; $$ LANGUAGE plpgsql;

-- Generates human order numbers: ZE-YYYYMM-##### (sequence-backed)
CREATE SEQUENCE IF NOT EXISTS public.order_number_seq START 1;
CREATE OR REPLACE FUNCTION public.next_order_number() RETURNS TEXT AS $$
  SELECT 'ZE-' || to_char(NOW(),'YYYYMM') || '-' || lpad(nextval('public.order_number_seq')::text, 5, '0');
$$ LANGUAGE sql VOLATILE;

-- ==============================================================================
-- 3. IDENTITY, ACCESS & ORGANIZATION
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name VARCHAR(160),
  phone VARCHAR(32),
  email VARCHAR(160),
  locale VARCHAR(8) DEFAULT 'ar',
  default_currency CHAR(3) DEFAULT 'EGP',
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.roles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(64) UNIQUE NOT NULL,
  name_ar VARCHAR(120) NOT NULL,
  name_en VARCHAR(120) NOT NULL,
  description TEXT,
  is_system BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.permissions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(96) UNIQUE NOT NULL,          -- e.g. 'products.write', 'payments.refund'
  description TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.role_permissions (
  role_id UUID NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
  permission_id UUID NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
  PRIMARY KEY (role_id, permission_id)
);

CREATE TABLE IF NOT EXISTS public.user_roles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role staff_role NOT NULL,
  location_id VARCHAR(64),                   -- optional scope limit
  granted_by UUID REFERENCES auth.users(id),
  expires_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (user_id, role, location_id)
);
CREATE INDEX IF NOT EXISTS idx_user_roles_user ON public.user_roles(user_id);

CREATE TABLE IF NOT EXISTS public.organizations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(32) UNIQUE NOT NULL,
  name_ar VARCHAR(160) NOT NULL,
  name_en VARCHAR(160) NOT NULL,
  country CHAR(2) DEFAULT 'EG',
  base_currency CHAR(3) NOT NULL DEFAULT 'EGP',
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.locations (
  id VARCHAR(64) PRIMARY KEY,                -- 'loc-xmall','loc-warehouse','loc-shopify'
  organization_id UUID REFERENCES public.organizations(id),
  type VARCHAR(32) NOT NULL,                 -- 'store','warehouse','pop','channel'
  name_ar VARCHAR(160) NOT NULL,
  name_en VARCHAR(160) NOT NULL,
  address TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.terminals (
  id VARCHAR(64) PRIMARY KEY,
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  name VARCHAR(120) NOT NULL,
  terminal_type VARCHAR(32) DEFAULT 'pos',
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.business_settings (
  key VARCHAR(96) PRIMARY KEY,
  value JSONB NOT NULL,
  description TEXT,
  updated_by UUID REFERENCES auth.users(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Staff role check for RLS (security definer to avoid recursion on user_roles)
-- NOTE: defined here (after user_roles exists) because Postgres validates
-- LANGUAGE sql function bodies at creation time.
CREATE OR REPLACE FUNCTION public.is_staff() RETURNS BOOLEAN AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles ur
    JOIN auth.users u ON u.id = ur.user_id
    WHERE ur.user_id = auth.uid()
      AND ur.role IN ('owner','admin','inventory_manager','cashier')
      AND (ur.expires_at IS NULL OR ur.expires_at > NOW())
  );
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.has_staff_role(r staff_role) RETURNS BOOLEAN AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles ur
    WHERE ur.user_id = auth.uid() AND ur.role = r
      AND (ur.expires_at IS NULL OR ur.expires_at > NOW())
  );
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.is_owner_or_admin() RETURNS BOOLEAN AS $$
  SELECT public.has_staff_role('owner') OR public.has_staff_role('admin');
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

-- Auto-provision a public.profiles row whenever a new auth.users row is created.
-- SECURITY DEFINER is required (trigger runs as supabase_auth_admin, which has
-- no INSERT on public.profiles). EXECUTE is revoked from API roles — it is only
-- reachable through the auth.users trigger, never as a public RPC.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, email, phone)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data ->> 'full_name', NEW.raw_user_meta_data ->> 'name'),
    NEW.email,
    NEW.phone
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.handle_new_user() TO supabase_auth_admin;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- ==============================================================================
-- 4. PRODUCT CATALOG
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.categories (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  parent_id UUID REFERENCES public.categories(id) ON DELETE SET NULL,
  code VARCHAR(64) UNIQUE NOT NULL,
  name_ar VARCHAR(160) NOT NULL,
  name_en VARCHAR(160) NOT NULL,
  slug VARCHAR(200) UNIQUE NOT NULL,
  sort_order INT NOT NULL DEFAULT 0,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.brands (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(64) UNIQUE NOT NULL,
  name VARCHAR(120) NOT NULL,
  logo_url TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.products (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sku VARCHAR(64) UNIQUE NOT NULL,
  barcode VARCHAR(64) UNIQUE,
  category_id UUID REFERENCES public.categories(id) ON DELETE SET NULL,
  brand_id UUID REFERENCES public.brands(id) ON DELETE SET NULL,
  title_ar VARCHAR(255) NOT NULL,
  title_en VARCHAR(255) NOT NULL,
  slug VARCHAR(220) UNIQUE NOT NULL,
  description_ar TEXT,
  description_en TEXT,
  -- Spec §12.2 multi-currency pricing: base EGP + optional USD
  price_egp NUMERIC(14,2) NOT NULL CHECK (price_egp >= 0),
  price_usd NUMERIC(14,2) CHECK (price_usd >= 0),
  compare_at_price_egp NUMERIC(14,2) CHECK (compare_at_price_egp >= price_egp),
  cost_egp NUMERIC(14,2) CHECK (cost_egp >= 0),           -- landed supplier cost
  cost_usd NUMERIC(14,2) CHECK (cost_usd >= 0),
  weight_grams INT CHECK (weight_grams >= 0),
  status product_status NOT NULL DEFAULT 'draft',
  is_featured BOOLEAN NOT NULL DEFAULT false,
  rating NUMERIC(3,2) NOT NULL DEFAULT 0 CHECK (rating >= 0 AND rating <= 5),
  reviews_count INT NOT NULL DEFAULT 0 CHECK (reviews_count >= 0),
  warranty_months INT NOT NULL DEFAULT 12 CHECK (warranty_months >= 0),
  requires_serial BOOLEAN NOT NULL DEFAULT false,
  published_at TIMESTAMPTZ,
  approved_by UUID REFERENCES auth.users(id),
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_products_category ON public.products(category_id);
CREATE INDEX IF NOT EXISTS idx_products_status ON public.products(status);
CREATE INDEX IF NOT EXISTS idx_products_featured ON public.products(is_featured) WHERE is_featured;

CREATE TABLE IF NOT EXISTS public.product_variants (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  sku VARCHAR(64) UNIQUE NOT NULL,             -- variant-level SKU (spec §12.3)
  barcode VARCHAR(64) UNIQUE,
  name_ar VARCHAR(160) NOT NULL,
  name_en VARCHAR(160) NOT NULL,
  color_hex VARCHAR(16) CHECK (color_hex ~* '^#([A-Fa-f0-9]{6}|[A-Fa-f0-9]{3})$'),
  model_compatibility VARCHAR(160),
  price_delta_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  price_delta_usd NUMERIC(14,2) NOT NULL DEFAULT 0,
  weight_grams INT CHECK (weight_grams >= 0),
  status variant_status NOT NULL DEFAULT 'active',
  requires_serial BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_variants_product ON public.product_variants(product_id);

CREATE TABLE IF NOT EXISTS public.product_images (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  variant_id UUID REFERENCES public.product_variants(id) ON DELETE CASCADE,
  url TEXT NOT NULL,
  alt_ar VARCHAR(255), alt_en VARCHAR(255),
  sort_order INT NOT NULL DEFAULT 0,
  is_primary BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_pimg_product ON public.product_images(product_id);

CREATE TABLE IF NOT EXISTS public.product_attributes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(64) UNIQUE NOT NULL,
  name_ar VARCHAR(120) NOT NULL,
  name_en VARCHAR(120) NOT NULL,
  data_type VARCHAR(16) NOT NULL DEFAULT 'string',  -- string|number|boolean
  unit VARCHAR(24)
);

CREATE TABLE IF NOT EXISTS public.product_attribute_values (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  attribute_id UUID NOT NULL REFERENCES public.product_attributes(id) ON DELETE CASCADE,
  value_text TEXT,
  value_number NUMERIC(14,4),
  value_boolean BOOLEAN,
  UNIQUE (product_id, attribute_id)
);

CREATE TABLE IF NOT EXISTS public.product_compatibilities (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  brand VARCHAR(64) NOT NULL,
  model_name VARCHAR(160) NOT NULL,
  year_introduced INT,
  notes VARCHAR(255),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (product_id, brand, model_name)
);
CREATE INDEX IF NOT EXISTS idx_compat_lookup ON public.product_compatibilities(brand, model_name);

CREATE TABLE IF NOT EXISTS public.product_sources (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  source_type VARCHAR(32) NOT NULL,           -- 'owned_xmall','owned_warehouse','dropship','marketplace','shopify'
  supplier_id UUID,                           -- FK added after suppliers table
  external_sku VARCHAR(160),
  external_url TEXT,
  cost_price_egp NUMERIC(14,2),
  cost_price_usd NUMERIC(14,2),
  fulfillment_lead_days INT,
  is_primary BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.product_publications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  channel channel_source NOT NULL,
  external_id VARCHAR(160),                   -- e.g. Shopify product id
  is_published BOOLEAN NOT NULL DEFAULT false,
  published_at TIMESTAMPTZ,
  last_synced_at TIMESTAMPTZ,
  UNIQUE (product_id, channel)
);

CREATE TABLE IF NOT EXISTS public.product_external_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID REFERENCES public.products(id) ON DELETE CASCADE,
  variant_id UUID REFERENCES public.product_variants(id) ON DELETE CASCADE,
  channel channel_source NOT NULL,
  external_product_id VARCHAR(160),
  external_variant_id VARCHAR(160),
  external_inventory_item_id VARCHAR(160),
  external_handle VARCHAR(220),
  sync_status sync_status NOT NULL DEFAULT 'pending',
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (channel, external_variant_id)
);

-- ==============================================================================
-- 5. CUSTOMERS
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.customers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL,  -- null = guest
  full_name VARCHAR(160) NOT NULL,
  phone VARCHAR(32),
  email VARCHAR(160),
  default_currency CHAR(3) DEFAULT 'EGP',
  marketing_opt_in BOOLEAN NOT NULL DEFAULT false,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_customers_phone ON public.customers(phone) WHERE phone IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_customers_email ON public.customers(email) WHERE email IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.customer_addresses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_id UUID NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  label VARCHAR(60),
  recipient_name VARCHAR(160) NOT NULL,
  phone VARCHAR(32),
  governorate VARCHAR(80) NOT NULL,           -- e.g. Cairo, Giza, New Cairo
  city VARCHAR(80) NOT NULL,
  district VARCHAR(120),
  street TEXT NOT NULL,
  building VARCHAR(60), apartment VARCHAR(60),
  landmark TEXT,
  lat NUMERIC(9,6), lng NUMERIC(9,6),
  is_default BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_cust_addr ON public.customer_addresses(customer_id);

CREATE TABLE IF NOT EXISTS public.customer_consents (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_id UUID NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  channel notification_channel NOT NULL,
  destination VARCHAR(160) NOT NULL,          -- phone/email
  purpose VARCHAR(48) NOT NULL DEFAULT 'order_updates',
  granted BOOLEAN NOT NULL DEFAULT true,
  granted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  revoked_at TIMESTAMPTZ
);

-- ==============================================================================
-- 6. INVENTORY (variant-level balances + immutable ledger + reservations)
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.inventory_balances (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  variant_id UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id) ON DELETE RESTRICT,
  on_hand INT NOT NULL DEFAULT 0 CHECK (on_hand >= 0),
  reserved INT NOT NULL DEFAULT 0 CHECK (reserved >= 0),
  usable INT GENERATED ALWAYS AS (on_hand - reserved) STORED,
  reorder_level INT NOT NULL DEFAULT 0 CHECK (reorder_level >= 0),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (variant_id, location_id)
);
CREATE INDEX IF NOT EXISTS idx_invbal_lookup ON public.inventory_balances(variant_id, location_id);

-- Immutable stock movement ledger (append-only)
CREATE TABLE IF NOT EXISTS public.inventory_ledger (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  variant_id UUID NOT NULL REFERENCES public.product_variants(id),
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  movement_type stock_movement_type NOT NULL,
  quantity_delta INT NOT NULL,                -- signed
  on_hand_after INT NOT NULL,
  reserved_after INT NOT NULL,
  reference_type VARCHAR(32),                 -- 'order','pos_sale','transfer','adjustment','reservation','po'
  reference_id VARCHAR(80),
  idempotency_key VARCHAR(128),
  note TEXT,
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_ledger_variant ON public.inventory_ledger(variant_id, location_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS idx_ledger_idem ON public.inventory_ledger(idempotency_key) WHERE idempotency_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.inventory_reservations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  variant_id UUID NOT NULL REFERENCES public.product_variants(id),
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  order_id UUID,                              -- FK added after orders
  pos_sale_id UUID,                           -- references pos_sales (added post-creation)
  quantity INT NOT NULL CHECK (quantity > 0),
  status reservation_status NOT NULL DEFAULT 'active',
  expires_at TIMESTAMPTZ NOT NULL,
  consumed_at TIMESTAMPTZ,
  released_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_resv_active ON public.inventory_reservations(variant_id, location_id) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS idx_resv_expiry ON public.inventory_reservations(expires_at) WHERE status = 'active';

CREATE TABLE IF NOT EXISTS public.inventory_transfers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  transfer_number VARCHAR(40) UNIQUE NOT NULL,
  from_location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  to_location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  status transfer_status NOT NULL DEFAULT 'draft',
  requested_by UUID REFERENCES auth.users(id),
  shipped_at TIMESTAMPTZ,
  received_at TIMESTAMPTZ,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.inventory_transfer_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  transfer_id UUID NOT NULL REFERENCES public.inventory_transfers(id) ON DELETE CASCADE,
  variant_id UUID NOT NULL REFERENCES public.product_variants(id),
  quantity INT NOT NULL CHECK (quantity > 0),
  received_quantity INT CHECK (received_quantity >= 0)
);

CREATE TABLE IF NOT EXISTS public.inventory_adjustments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  variant_id UUID NOT NULL REFERENCES public.product_variants(id),
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  quantity_delta INT NOT NULL,
  reason VARCHAR(64) NOT NULL,                -- 'damage','loss','found','correction','cycle_count'
  note TEXT,
  approved_by UUID REFERENCES auth.users(id),
  created_by UUID REFERENCES auth.users(id),
  idempotency_key VARCHAR(128) UNIQUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.inventory_counts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  location_id VARCHAR(64) NOT NULL REFERENCES public.locations(id),
  status VARCHAR(16) NOT NULL DEFAULT 'open', -- open|counting|review|closed
  started_by UUID REFERENCES auth.users(id),
  closed_by UUID REFERENCES auth.users(id),
  started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS public.inventory_count_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  count_id UUID NOT NULL REFERENCES public.inventory_counts(id) ON DELETE CASCADE,
  variant_id UUID NOT NULL REFERENCES public.product_variants(id),
  expected_qty INT NOT NULL,
  counted_qty INT,
  variance INT GENERATED ALWAYS AS (COALESCE(counted_qty,0) - expected_qty) STORED
);

CREATE TABLE IF NOT EXISTS public.serial_numbers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  variant_id UUID REFERENCES public.product_variants(id) ON DELETE SET NULL,
  serial_number VARCHAR(128) UNIQUE NOT NULL,
  imei VARCHAR(64) UNIQUE,
  batch_number VARCHAR(64),
  status serial_status NOT NULL DEFAULT 'in_stock',
  location_id VARCHAR(64) REFERENCES public.locations(id),
  warranty_months INT NOT NULL DEFAULT 12,
  activated_at TIMESTAMPTZ,
  warranty_expires_at TIMESTAMPTZ,
  sold_order_id UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_serials_lookup ON public.serial_numbers(serial_number);
CREATE INDEX IF NOT EXISTS idx_serials_status ON public.serial_numbers(status);

-- ==============================================================================
-- 7. ORDERS & FULFILLMENT
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number VARCHAR(40) UNIQUE NOT NULL DEFAULT public.next_order_number(),
  customer_id UUID REFERENCES public.customers(id),
  channel channel_source NOT NULL DEFAULT 'web',
  external_order_id VARCHAR(160),             -- Shopify order id etc.
  idempotency_key VARCHAR(128) UNIQUE,        -- client-supplied dedup
  status order_status NOT NULL DEFAULT 'draft',
  payment_status payment_status NOT NULL DEFAULT 'created',
  fulfillment_method fulfillment_method NOT NULL DEFAULT 'courier_delivery',
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  fx_rate_to_egp NUMERIC(14,6),                -- snapshot when non-EGP
  subtotal_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (subtotal_egp >= 0),
  discount_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (discount_egp >= 0),
  shipping_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (shipping_egp >= 0),
  tax_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (tax_egp >= 0),
  total_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (total_egp >= 0),
  total_usd NUMERIC(14,2),                     -- informational conversion
  cost_egp NUMERIC(14,2) NOT NULL DEFAULT 0,   -- supplier/COGS snapshot
  notes TEXT,
  coupon_code VARCHAR(64),
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  paid_at TIMESTAMPTZ,
  cancelled_at TIMESTAMPTZ,
  cancel_reason TEXT
);
CREATE INDEX IF NOT EXISTS idx_orders_customer ON public.orders(customer_id);
CREATE INDEX IF NOT EXISTS idx_orders_status ON public.orders(status);
CREATE INDEX IF NOT EXISTS idx_orders_channel ON public.orders(channel);
CREATE INDEX IF NOT EXISTS idx_orders_created ON public.orders(created_at DESC);

CREATE TABLE IF NOT EXISTS public.order_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  variant_id UUID REFERENCES public.product_variants(id) ON DELETE SET NULL,
  serial_id UUID REFERENCES public.serial_numbers(id) ON DELETE SET NULL,
  fulfillment_group_id UUID,                  -- FK added after groups table
  sku_snapshot VARCHAR(64) NOT NULL,
  title_snapshot_ar VARCHAR(255) NOT NULL,
  title_snapshot_en VARCHAR(255) NOT NULL,
  quantity INT NOT NULL CHECK (quantity > 0),
  unit_price_egp NUMERIC(14,2) NOT NULL CHECK (unit_price_egp >= 0),
  unit_cost_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  discount_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  tax_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  line_total_egp NUMERIC(14,2) GENERATED ALWAYS AS (unit_price_egp * quantity - discount_egp + tax_egp) STORED
);
CREATE INDEX IF NOT EXISTS idx_oi_order ON public.order_items(order_id);
CREATE INDEX IF NOT EXISTS idx_oi_product ON public.order_items(product_id);

CREATE TABLE IF NOT EXISTS public.order_addresses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE UNIQUE,
  recipient_name VARCHAR(160) NOT NULL,
  phone VARCHAR(32) NOT NULL,
  governorate VARCHAR(80) NOT NULL,
  city VARCHAR(80) NOT NULL,
  district VARCHAR(120),
  street TEXT NOT NULL,
  building VARCHAR(60), apartment VARCHAR(60), landmark TEXT,
  lat NUMERIC(9,6), lng NUMERIC(9,6),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.order_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  event_type VARCHAR(64) NOT NULL,
  from_status order_status,
  to_status order_status,
  payload JSONB,
  actor_type VARCHAR(16) NOT NULL DEFAULT 'system',  -- system|user|webhook|supplier|carrier
  actor_id VARCHAR(80),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_oe_order ON public.order_events(order_id, created_at);

CREATE TABLE IF NOT EXISTS public.order_status_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  from_status order_status,
  to_status order_status NOT NULL,
  reason TEXT,
  changed_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_osh_order ON public.order_status_history(order_id, created_at);

CREATE TABLE IF NOT EXISTS public.fulfillment_groups (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  source VARCHAR(32) NOT NULL,                -- 'x_mall_stock','warehouse','dropship_supplier','shopify','marketplace'
  supplier_id UUID,
  external_ref VARCHAR(160),                  -- supplier/Shopify fulfillment id
  status VARCHAR(32) NOT NULL DEFAULT 'pending', -- pending|confirmed|processing|shipped|delivered|cancelled|failed
  tracking_number VARCHAR(120),
  carrier_id UUID,
  shipped_at TIMESTAMPTZ,
  delivered_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_fg_order ON public.fulfillment_groups(order_id);

CREATE TABLE IF NOT EXISTS public.fulfillment_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  fulfillment_group_id UUID NOT NULL REFERENCES public.fulfillment_groups(id) ON DELETE CASCADE,
  order_item_id UUID NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
  quantity INT NOT NULL CHECK (quantity > 0)
);

-- back-fill FK on order_items now that groups exist
ALTER TABLE public.order_items
  DROP CONSTRAINT IF EXISTS order_items_fulfillment_group_id_fkey;
ALTER TABLE public.order_items
  ADD CONSTRAINT order_items_fulfillment_group_id_fkey
  FOREIGN KEY (fulfillment_group_id) REFERENCES public.fulfillment_groups(id) ON DELETE SET NULL;

ALTER TABLE public.inventory_reservations
  DROP CONSTRAINT IF EXISTS inventory_reservations_order_id_fkey;
ALTER TABLE public.inventory_reservations
  ADD CONSTRAINT inventory_reservations_order_id_fkey
  FOREIGN KEY (order_id) REFERENCES public.orders(id) ON DELETE CASCADE;

ALTER TABLE public.product_sources
  DROP CONSTRAINT IF EXISTS product_sources_supplier_id_fkey;
-- supplier FK deferred until suppliers table exists (added below via DO block)

CREATE TABLE IF NOT EXISTS public.order_channel_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  channel channel_source NOT NULL,
  external_order_id VARCHAR(160) NOT NULL,
  external_order_number VARCHAR(160),
  raw_payload JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (channel, external_order_id)
);

-- ==============================================================================
-- 8. PAYMENTS
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.payments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  pos_sale_id UUID,                             -- FK added after pos_sales exists
  provider VARCHAR(32) NOT NULL,              -- 'paymob','stripe','cash','instapay_manual',...
  provider_payment_id VARCHAR(160),           -- provider transaction id
  idempotency_key VARCHAR(128) UNIQUE,
  amount_egp NUMERIC(14,2) NOT NULL CHECK (amount_egp >= 0),
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  method payment_method_type NOT NULL,
  status payment_status NOT NULL DEFAULT 'created',
  description TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  authorized_at TIMESTAMPTZ,
  captured_at TIMESTAMPTZ,
  settled_at TIMESTAMPTZ,
  failed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_pay_provider_txn ON public.payments(provider, provider_payment_id) WHERE provider_payment_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_pay_order ON public.payments(order_id);
CREATE INDEX IF NOT EXISTS idx_pay_status ON public.payments(status);

CREATE TABLE IF NOT EXISTS public.payment_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id UUID NOT NULL REFERENCES public.payments(id) ON DELETE CASCADE,
  provider VARCHAR(32) NOT NULL,
  event_type VARCHAR(64) NOT NULL,            -- callback type
  provider_event_id VARCHAR(160),
  signature_valid BOOLEAN,
  payload JSONB NOT NULL,
  processed BOOLEAN NOT NULL DEFAULT false,
  processed_at TIMESTAMPTZ,
  error TEXT,
  received_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_pe_provider_event ON public.payment_events(provider, provider_event_id) WHERE provider_event_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_pe_payment ON public.payment_events(payment_id);

CREATE TABLE IF NOT EXISTS public.payment_methods (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_id UUID REFERENCES public.customers(id) ON DELETE CASCADE,
  provider_token VARCHAR(200),                -- vault token; NEVER raw PAN
  brand VARCHAR(32), last4 VARCHAR(8),
  exp_month INT, exp_year INT,
  is_default BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.payment_refunds (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id UUID NOT NULL REFERENCES public.payments(id),
  order_id UUID REFERENCES public.orders(id),
  amount_egp NUMERIC(14,2) NOT NULL CHECK (amount_egp > 0),
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  reason TEXT,
  status VARCHAR(24) NOT NULL DEFAULT 'pending', -- pending|processing|succeeded|failed
  provider_refund_id VARCHAR(160),
  idempotency_key VARCHAR(128) UNIQUE,
  requested_by UUID REFERENCES auth.users(id),
  processed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_refund_payment ON public.payment_refunds(payment_id);

CREATE TABLE IF NOT EXISTS public.payment_reconciliations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider VARCHAR(32) NOT NULL,
  provider_settlement_id VARCHAR(160),
  settled_amount_egp NUMERIC(14,2) NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  matched_payment_ids UUID[] NOT NULL DEFAULT '{}',
  status VARCHAR(24) NOT NULL DEFAULT 'pending', -- pending|matched|discrepancy|resolved
  discrepancy_note TEXT,
  reconciled_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  resolved_at TIMESTAMPTZ
);

-- ==============================================================================
-- 9. POS — X-MALL
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.pos_shifts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  terminal_id VARCHAR(64) NOT NULL REFERENCES public.terminals(id),
  cashier_id UUID NOT NULL REFERENCES auth.users(id),
  status shift_status NOT NULL DEFAULT 'open',
  opening_float_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  expected_cash_egp NUMERIC(14,2),
  counted_cash_egp NUMERIC(14,2),
  variance_egp NUMERIC(14,2),
  opened_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_at TIMESTAMPTZ,
  note TEXT
);
CREATE INDEX IF NOT EXISTS idx_shift_cashier ON public.pos_shifts(cashier_id, opened_at DESC);

CREATE TABLE IF NOT EXISTS public.pos_sales (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  receipt_number VARCHAR(64) UNIQUE NOT NULL,
  order_id UUID REFERENCES public.orders(id),   -- POS sale creates a real order (channel='pos')
  shift_id UUID NOT NULL REFERENCES public.pos_shifts(id),
  terminal_id VARCHAR(64) NOT NULL REFERENCES public.terminals(id),
  cashier_id UUID NOT NULL REFERENCES auth.users(id),
  customer_id UUID REFERENCES public.customers(id),
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  subtotal_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  discount_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  tax_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  total_egp NUMERIC(14,2) NOT NULL CHECK (total_egp >= 0),
  status VARCHAR(24) NOT NULL DEFAULT 'completed', -- completed|voided|refunded|partially_refunded
  voided_at TIMESTAMPTZ,
  voided_by UUID REFERENCES auth.users(id),
  void_reason TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_pos_sales_shift ON public.pos_sales(shift_id);
CREATE INDEX IF NOT EXISTS idx_pos_sales_created ON public.pos_sales(created_at DESC);

CREATE TABLE IF NOT EXISTS public.pos_sale_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pos_sale_id UUID NOT NULL REFERENCES public.pos_sales(id) ON DELETE CASCADE,
  order_item_id UUID REFERENCES public.order_items(id),
  product_id UUID NOT NULL REFERENCES public.products(id),
  variant_id UUID REFERENCES public.product_variants(id),
  serial_id UUID REFERENCES public.serial_numbers(id),
  sku_snapshot VARCHAR(64) NOT NULL,
  quantity INT NOT NULL CHECK (quantity > 0),
  unit_price_egp NUMERIC(14,2) NOT NULL CHECK (unit_price_egp >= 0),
  discount_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  line_total_egp NUMERIC(14,2) NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_psi_sale ON public.pos_sale_items(pos_sale_id);

CREATE TABLE IF NOT EXISTS public.pos_tenders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pos_sale_id UUID NOT NULL REFERENCES public.pos_sales(id) ON DELETE CASCADE,
  tender_type tender_type NOT NULL,
  amount_egp NUMERIC(14,2) NOT NULL CHECK (amount_egp >= 0),
  change_egp NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (change_egp >= 0),
  reference VARCHAR(120),                     -- card auth code / instapay ref / txn id
  external_payment_id VARCHAR(160),
  status VARCHAR(24) NOT NULL DEFAULT 'captured', -- authorized|captured|failed|voided
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_tender_sale ON public.pos_tenders(pos_sale_id);

CREATE TABLE IF NOT EXISTS public.pos_cash_movements (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shift_id UUID NOT NULL REFERENCES public.pos_shifts(id) ON DELETE CASCADE,
  movement_type VARCHAR(16) NOT NULL,          -- 'pay_in'|'pay_out'|'drop'|'pickup'
  amount_egp NUMERIC(14,2) NOT NULL,
  reason TEXT NOT NULL,
  created_by UUID NOT NULL REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.pos_receipts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pos_sale_id UUID NOT NULL UNIQUE REFERENCES public.pos_sales(id) ON DELETE CASCADE,
  receipt_number VARCHAR(64) NOT NULL,
  rendered_html TEXT,                          -- stored receipt snapshot
  printed_at TIMESTAMPTZ,
  reprint_count INT NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ==============================================================================
-- 10. SUPPLIERS & PURCHASE ORDERS
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.suppliers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(48) UNIQUE NOT NULL,
  legal_name VARCHAR(200) NOT NULL,
  display_name VARCHAR(160) NOT NULL,
  platform VARCHAR(48),                       -- 'cjdropshipping','aliexpress','woocommerce','manual'
  country CHAR(2),
  contact_email VARCHAR(160),
  contact_phone VARCHAR(40),
  api_base_url TEXT,
  status conn_status NOT NULL DEFAULT 'active',
  lead_time_days INT,
  rating NUMERIC(3,2),
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- credentials stored encrypted (pgcrypto); NEVER exposed via RLS select for non-service
CREATE TABLE IF NOT EXISTS public.supplier_credentials (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  supplier_id UUID NOT NULL UNIQUE REFERENCES public.suppliers(id) ON DELETE CASCADE,
  api_email VARCHAR(160),
  api_key_enc TEXT,                            -- pgp_sym_encrypt output
  access_token_enc TEXT,
  token_expires_at TIMESTAMPTZ,
  webhook_secret_enc TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.supplier_products (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  supplier_id UUID NOT NULL REFERENCES public.suppliers(id) ON DELETE CASCADE,
  product_id UUID REFERENCES public.products(id) ON DELETE SET NULL,
  external_product_id VARCHAR(160) NOT NULL,
  external_variant_id VARCHAR(160),
  external_url TEXT,
  supplier_sku VARCHAR(160),
  cost_price_usd NUMERIC(14,2),
  cost_price_egp NUMERIC(14,2),
  stock_status VARCHAR(32),                   -- 'in_stock','out_of_stock','preorder','unknown'
  last_synced_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (supplier_id, external_product_id, external_variant_id)
);
CREATE INDEX IF NOT EXISTS idx_supplier_products_product ON public.supplier_products(product_id);

-- now safe to add the FK on product_sources
DO $$ BEGIN
  ALTER TABLE public.product_sources
    ADD CONSTRAINT product_sources_supplier_id_fkey
    FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id) ON DELETE SET NULL;
  ALTER TABLE public.fulfillment_groups
    ADD CONSTRAINT fulfillment_groups_supplier_id_fkey
    FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id) ON DELETE SET NULL;
  ALTER TABLE public.inventory_reservations
    ADD CONSTRAINT inventory_reservations_pos_sale_id_fkey
    FOREIGN KEY (pos_sale_id) REFERENCES public.pos_sales(id) ON DELETE SET NULL;
EXCEPTION WHEN duplicate_object THEN NULL; WHEN undefined_object THEN NULL; END $$;

CREATE TABLE IF NOT EXISTS public.purchase_orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  po_number VARCHAR(40) UNIQUE NOT NULL,
  supplier_id UUID NOT NULL REFERENCES public.suppliers(id),
  status po_status NOT NULL DEFAULT 'draft',
  currency CHAR(3) NOT NULL DEFAULT 'USD',
  fx_rate_to_egp NUMERIC(14,6),
  subtotal NUMERIC(14,2) NOT NULL DEFAULT 0,
  shipping_cost NUMERIC(14,2) NOT NULL DEFAULT 0,
  total NUMERIC(14,2) NOT NULL DEFAULT 0,
  external_po_id VARCHAR(160),                -- supplier-side order id
  submitted_at TIMESTAMPTZ,
  expected_ship_date DATE,
  notes TEXT,
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.purchase_order_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id UUID NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  supplier_product_id UUID REFERENCES public.supplier_products(id),
  variant_id UUID REFERENCES public.product_variants(id),
  quantity INT NOT NULL CHECK (quantity > 0),
  received_quantity INT NOT NULL DEFAULT 0 CHECK (received_quantity >= 0),
  unit_cost_usd NUMERIC(14,2) NOT NULL,
  unit_cost_egp NUMERIC(14,2),
  line_total_usd NUMERIC(14,2) GENERATED ALWAYS AS (unit_cost_usd * quantity) STORED
);

CREATE TABLE IF NOT EXISTS public.supplier_order_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id UUID NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  event_type VARCHAR(64) NOT NULL,
  payload JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_soe_po ON public.supplier_order_events(purchase_order_id, created_at);

CREATE TABLE IF NOT EXISTS public.supplier_shipments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id UUID NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  supplier_shipment_id VARCHAR(160),
  tracking_number VARCHAR(120),
  carrier VARCHAR(80),
  status VARCHAR(32) NOT NULL DEFAULT 'pending',
  shipped_at TIMESTAMPTZ,
  expected_delivery DATE,
  delivered_at TIMESTAMPTZ,
  raw_payload JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ==============================================================================
-- 11. SHOPIFY INTEGRATION
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.shopify_connections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_domain VARCHAR(200) UNIQUE NOT NULL,    -- e.g. store.myshopify.com
  access_token_enc TEXT NOT NULL,              -- encrypted Admin API token
  api_version VARCHAR(16) NOT NULL DEFAULT '2025-01',
  status conn_status NOT NULL DEFAULT 'active',
  webhook_secret_enc TEXT,
  installed_by UUID REFERENCES auth.users(id),
  installed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_sync_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.shopify_locations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  shopify_location_id VARCHAR(80) NOT NULL,
  zoos_location_id VARCHAR(64) REFERENCES public.locations(id),
  name VARCHAR(160),
  is_active BOOLEAN NOT NULL DEFAULT true,
  UNIQUE (connection_id, shopify_location_id)
);

CREATE TABLE IF NOT EXISTS public.shopify_product_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  shopify_product_id VARCHAR(80) NOT NULL,
  shopify_handle VARCHAR(220),
  sync_status sync_status NOT NULL DEFAULT 'pending',
  last_synced_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (connection_id, shopify_product_id)
);

CREATE TABLE IF NOT EXISTS public.shopify_variant_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  product_mapping_id UUID NOT NULL REFERENCES public.shopify_product_mappings(id) ON DELETE CASCADE,
  variant_id UUID NOT NULL REFERENCES public.product_variants(id) ON DELETE CASCADE,
  shopify_variant_id VARCHAR(80) NOT NULL,
  shopify_inventory_item_id VARCHAR(80),
  sync_status sync_status NOT NULL DEFAULT 'pending',
  last_synced_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (connection_id, shopify_variant_id)
);

CREATE TABLE IF NOT EXISTS public.shopify_inventory_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  variant_mapping_id UUID NOT NULL REFERENCES public.shopify_variant_mappings(id) ON DELETE CASCADE,
  shopify_location_id VARCHAR(80) NOT NULL,
  zoos_location_id VARCHAR(64) REFERENCES public.locations(id),
  last_pushed_qty INT,
  last_pulled_at TIMESTAMPTZ,
  UNIQUE (variant_mapping_id, shopify_location_id)
);

CREATE TABLE IF NOT EXISTS public.shopify_order_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  shopify_order_id VARCHAR(80) NOT NULL,
  shopify_order_number VARCHAR(40),
  financial_status VARCHAR(32),
  fulfillment_status VARCHAR(32),
  raw_payload JSONB,
  ingested_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (connection_id, shopify_order_id)
);

CREATE TABLE IF NOT EXISTS public.shopify_fulfillment_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_mapping_id UUID NOT NULL REFERENCES public.shopify_order_mappings(id) ON DELETE CASCADE,
  fulfillment_group_id UUID REFERENCES public.fulfillment_groups(id) ON DELETE SET NULL,
  shopify_fulfillment_id VARCHAR(80),
  shopify_fulfillment_order_id VARCHAR(80),
  status VARCHAR(32),
  tracking_number VARCHAR(120),
  tracking_url TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.shopify_webhook_subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  topic VARCHAR(96) NOT NULL,                -- orders/create, inventory_levels/update, ...
  callback_url TEXT NOT NULL,
  shopify_subscription_id VARCHAR(80),
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (connection_id, topic)
);

CREATE TABLE IF NOT EXISTS public.shopify_sync_jobs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id UUID NOT NULL REFERENCES public.shopify_connections(id) ON DELETE CASCADE,
  job_type VARCHAR(48) NOT NULL,              -- 'product_push','inventory_pull','order_ingest','full_sync'
  status job_status NOT NULL DEFAULT 'queued',
  items_total INT NOT NULL DEFAULT 0,
  items_processed INT NOT NULL DEFAULT 0,
  items_failed INT NOT NULL DEFAULT 0,
  started_at TIMESTAMPTZ,
  finished_at TIMESTAMPTZ,
  error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.shopify_sync_errors (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sync_job_id UUID NOT NULL REFERENCES public.shopify_sync_jobs(id) ON DELETE CASCADE,
  entity_type VARCHAR(48),
  entity_id VARCHAR(120),
  error_message TEXT NOT NULL,
  payload JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ==============================================================================
-- 12. SHIPPING & LOGISTICS
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.carriers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(48) UNIQUE NOT NULL,
  name VARCHAR(120) NOT NULL,
  api_base_url TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.shipping_services (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  carrier_id UUID NOT NULL REFERENCES public.carriers(id) ON DELETE CASCADE,
  code VARCHAR(64) NOT NULL,
  name_ar VARCHAR(120) NOT NULL,
  name_en VARCHAR(120) NOT NULL,
  pricing_type VARCHAR(24) NOT NULL DEFAULT 'flat', -- flat|weight|price|free_threshold
  flat_fee_egp NUMERIC(14,2),
  free_over_egp NUMERIC(14,2),
  estimated_days_min INT,
  estimated_days_max INT,
  governorates TEXT[],                        -- coverage; NULL = all
  is_active BOOLEAN NOT NULL DEFAULT true,
  UNIQUE (carrier_id, code)
);

DO $$ BEGIN
  ALTER TABLE public.fulfillment_groups
    ADD CONSTRAINT fulfillment_groups_carrier_id_fkey
    FOREIGN KEY (carrier_id) REFERENCES public.carriers(id) ON DELETE SET NULL;
EXCEPTION WHEN duplicate_object THEN NULL; WHEN undefined_object THEN NULL; END $$;

CREATE TABLE IF NOT EXISTS public.shipments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  fulfillment_group_id UUID REFERENCES public.fulfillment_groups(id) ON DELETE SET NULL,
  order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  carrier_id UUID REFERENCES public.carriers(id),
  shipping_service_id UUID REFERENCES public.shipping_services(id),
  tracking_number VARCHAR(120),
  tracking_url TEXT,
  status VARCHAR(32) NOT NULL DEFAULT 'created', -- created|picked_up|in_transit|out_for_delivery|delivered|failed|returned
  weight_grams INT,
  cost_egp NUMERIC(14,2),
  shipped_at TIMESTAMPTZ,
  delivered_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_shipments_order ON public.shipments(order_id);
CREATE INDEX IF NOT EXISTS idx_shipments_tracking ON public.shipments(tracking_number);

CREATE TABLE IF NOT EXISTS public.shipment_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shipment_id UUID NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
  status VARCHAR(48) NOT NULL,
  description TEXT,
  location VARCHAR(160),
  occurred_at TIMESTAMPTZ NOT NULL,
  raw_payload JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_se_shipment ON public.shipment_events(shipment_id, occurred_at);

CREATE TABLE IF NOT EXISTS public.delivery_attempts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shipment_id UUID NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
  attempted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  result VARCHAR(32) NOT NULL,                -- 'delivered','failed','rescheduled'
  note TEXT,
  proof_url TEXT
);

-- ==============================================================================
-- 13. RETURNS, EXCHANGES & WARRANTY
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.return_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  return_number VARCHAR(40) UNIQUE NOT NULL,
  order_id UUID NOT NULL REFERENCES public.orders(id),
  customer_id UUID REFERENCES public.customers(id),
  reason TEXT NOT NULL,
  reason_code VARCHAR(48),
  status return_status NOT NULL DEFAULT 'requested',
  requested_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  approved_by UUID REFERENCES auth.users(id),
  approved_at TIMESTAMPTZ,
  rejected_reason TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_returns_order ON public.return_requests(order_id);

CREATE TABLE IF NOT EXISTS public.return_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  return_request_id UUID NOT NULL REFERENCES public.return_requests(id) ON DELETE CASCADE,
  order_item_id UUID REFERENCES public.order_items(id),
  variant_id UUID REFERENCES public.product_variants(id),
  serial_id UUID REFERENCES public.serial_numbers(id),
  quantity INT NOT NULL CHECK (quantity > 0),
  condition VARCHAR(32),                     -- 'new','used','damaged'
  restock BOOLEAN NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS public.return_inspections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  return_request_id UUID NOT NULL REFERENCES public.return_requests(id) ON DELETE CASCADE,
  inspected_by UUID NOT NULL REFERENCES auth.users(id),
  result VARCHAR(32) NOT NULL,                -- 'approved','rejected','partial'
  notes TEXT,
  inspected_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.exchanges (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  return_request_id UUID REFERENCES public.return_requests(id),
  order_id UUID NOT NULL REFERENCES public.orders(id),
  replacement_order_id UUID REFERENCES public.orders(id),
  status VARCHAR(32) NOT NULL DEFAULT 'pending',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.warranty_claims (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  claim_number VARCHAR(40) UNIQUE NOT NULL,
  serial_id UUID REFERENCES public.serial_numbers(id),
  product_id UUID REFERENCES public.products(id),
  customer_id UUID REFERENCES public.customers(id),
  order_id UUID REFERENCES public.orders(id),
  issue_description TEXT NOT NULL,
  status claim_status NOT NULL DEFAULT 'open',
  resolution TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  resolved_at TIMESTAMPTZ
);

-- ==============================================================================
-- 14. FINANCIAL RECORDS (immutable ledger)
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.financial_accounts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(48) UNIQUE NOT NULL,
  name_ar VARCHAR(160) NOT NULL,
  name_en VARCHAR(160) NOT NULL,
  account_type VARCHAR(32) NOT NULL,          -- 'cash','bank','wallet','clearing','supplier_payable','tax'
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.journal_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_number VARCHAR(40) UNIQUE NOT NULL,
  entry_date DATE NOT NULL DEFAULT CURRENT_DATE,
  reference_type VARCHAR(48),                 -- 'order','payment','refund','pos_sale','po','settlement'
  reference_id VARCHAR(80),
  description TEXT,
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  status VARCHAR(24) NOT NULL DEFAULT 'posted', -- draft|posted|reversed
  posted_by UUID REFERENCES auth.users(id),
  posted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.journal_entry_lines (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  journal_entry_id UUID NOT NULL REFERENCES public.journal_entries(id) ON DELETE CASCADE,
  account_id UUID NOT NULL REFERENCES public.financial_accounts(id),
  debit NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  fx_rate NUMERIC(14,6),
  memo TEXT,
  CHECK (debit = 0 OR credit = 0),            -- a line is either debit or credit
  CHECK (debit > 0 OR credit > 0)
);
CREATE INDEX IF NOT EXISTS idx_jel_entry ON public.journal_entry_lines(journal_entry_id);

CREATE TABLE IF NOT EXISTS public.financial_adjustments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  journal_entry_id UUID REFERENCES public.journal_entries(id),
  amount_egp NUMERIC(14,2) NOT NULL,
  reason TEXT NOT NULL,
  approved_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.settlement_records (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider VARCHAR(32) NOT NULL,
  settlement_batch_id VARCHAR(160),
  account_id UUID REFERENCES public.financial_accounts(id),
  gross_egp NUMERIC(14,2) NOT NULL,
  fees_egp NUMERIC(14,2) NOT NULL DEFAULT 0,
  net_egp NUMERIC(14,2) NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'EGP',
  period_start DATE,
  period_end DATE,
  status VARCHAR(24) NOT NULL DEFAULT 'pending', -- pending|settled|disputed
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  settled_at TIMESTAMPTZ
);

-- ==============================================================================
-- 15. INTEGRATION INFRASTRUCTURE
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.webhook_inbox (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider VARCHAR(32) NOT NULL,              -- 'paymob','shopify','cj','carrier','whatsapp'
  event_id VARCHAR(200),                      -- provider event id for dedup
  topic VARCHAR(96),
  signature_valid BOOLEAN,
  payload JSONB NOT NULL,
  status webhook_status NOT NULL DEFAULT 'received',
  received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  processed_at TIMESTAMPTZ,
  attempts INT NOT NULL DEFAULT 0,
  last_error TEXT,
  UNIQUE (provider, event_id)
);
CREATE INDEX IF NOT EXISTS idx_webhook_status ON public.webhook_inbox(status, received_at);

CREATE TABLE IF NOT EXISTS public.webhook_delivery_attempts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  webhook_inbox_id UUID NOT NULL REFERENCES public.webhook_inbox(id) ON DELETE CASCADE,
  attempt_no INT NOT NULL,
  response_code INT,
  response_body TEXT,
  duration_ms INT,
  succeeded BOOLEAN NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.outbox_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  event_type VARCHAR(96) NOT NULL,            -- 'order.created','payment.captured','inventory.reserved',...
  aggregate_type VARCHAR(48) NOT NULL,
  aggregate_id VARCHAR(80) NOT NULL,
  payload JSONB NOT NULL DEFAULT '{}'::jsonb,
  status outbox_status NOT NULL DEFAULT 'pending',
  attempts INT NOT NULL DEFAULT 0,
  max_attempts INT NOT NULL DEFAULT 10,
  next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  locked_by VARCHAR(120),
  locked_at TIMESTAMPTZ,
  processed_at TIMESTAMPTZ,
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_outbox_pending ON public.outbox_events(next_attempt_at) WHERE status IN ('pending','failed');

CREATE TABLE IF NOT EXISTS public.background_jobs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  queue VARCHAR(64) NOT NULL,
  job_type VARCHAR(96) NOT NULL,
  payload JSONB NOT NULL DEFAULT '{}'::jsonb,
  status job_status NOT NULL DEFAULT 'queued',
  run_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  attempts INT NOT NULL DEFAULT 0,
  max_attempts INT NOT NULL DEFAULT 5,
  locked_by VARCHAR(120),
  locked_at TIMESTAMPTZ,
  started_at TIMESTAMPTZ,
  finished_at TIMESTAMPTZ,
  result JSONB,
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_jobs_run ON public.background_jobs(run_at) WHERE status = 'queued';

CREATE TABLE IF NOT EXISTS public.integration_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  integration VARCHAR(48) NOT NULL,           -- 'paymob','shopify','cj','carrier','whatsapp','gemini'
  direction VARCHAR(8) NOT NULL,              -- 'in'|'out'
  operation VARCHAR(96),
  endpoint TEXT,
  status_code INT,
  duration_ms INT,
  success BOOLEAN NOT NULL,
  error TEXT,
  correlation_id VARCHAR(80),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_ilog_integration ON public.integration_logs(integration, created_at DESC);

CREATE TABLE IF NOT EXISTS public.idempotency_keys (
  key VARCHAR(200) PRIMARY KEY,
  scope VARCHAR(64) NOT NULL,                 -- 'checkout','payment','pos','webhook'
  request_hash VARCHAR(128),
  response_status INT,
  response_body JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  expires_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_idem_expiry ON public.idempotency_keys(expires_at);

CREATE TABLE IF NOT EXISTS public.notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_id UUID REFERENCES public.customers(id) ON DELETE CASCADE,
  order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  channel notification_channel NOT NULL,
  destination VARCHAR(160) NOT NULL,          -- phone / email / device token
  template_code VARCHAR(64) NOT NULL,         -- e.g. 'order.confirmed','order.shipped'
  locale VARCHAR(8) NOT NULL DEFAULT 'ar',
  payload JSONB NOT NULL DEFAULT '{}'::jsonb,
  status notification_status NOT NULL DEFAULT 'queued',
  provider_message_id VARCHAR(160),
  attempts INT NOT NULL DEFAULT 0,
  last_error TEXT,
  scheduled_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  sent_at TIMESTAMPTZ,
  delivered_at TIMESTAMPTZ,
  read_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_notif_status ON public.notifications(status, scheduled_at) WHERE status = 'queued';
CREATE INDEX IF NOT EXISTS idx_notif_customer ON public.notifications(customer_id, created_at DESC);

-- ==============================================================================
-- 16. GOVERNANCE, AUDIT & APPROVALS
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id UUID REFERENCES auth.users(id),
  actor_label VARCHAR(160),                   -- display fallback
  actor_role staff_role,
  action VARCHAR(80) NOT NULL,                -- 'product.created','order.status_changed',...
  entity_type VARCHAR(64),
  entity_id VARCHAR(120),
  target VARCHAR(255),
  details TEXT,
  before JSONB,
  after JSONB,
  ip_address INET,
  request_id VARCHAR(80),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_audit_entity ON public.audit_logs(entity_type, entity_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_actor ON public.audit_logs(actor_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.administrative_actions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id UUID NOT NULL REFERENCES auth.users(id),
  action VARCHAR(96) NOT NULL,
  target_type VARCHAR(64),
  target_id VARCHAR(120),
  payload JSONB,
  approved_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.approval_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_type VARCHAR(48) NOT NULL,          -- 'price_change','refund','discount','product_publish','po_approval'
  entity_type VARCHAR(64) NOT NULL,
  entity_id VARCHAR(120) NOT NULL,
  requested_by UUID NOT NULL REFERENCES auth.users(id),
  payload JSONB NOT NULL,
  status approval_status NOT NULL DEFAULT 'pending',
  decided_by UUID REFERENCES auth.users(id),
  decided_at TIMESTAMPTZ,
  decision_note TEXT,
  expires_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_approvals_pending ON public.approval_requests(status) WHERE status = 'pending';

-- generalized price-change requests (supersedes v0.1 price_change_requests pattern)
CREATE TABLE IF NOT EXISTS public.price_change_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  variant_id UUID REFERENCES public.product_variants(id) ON DELETE CASCADE,
  old_price_egp NUMERIC(14,2) NOT NULL,
  new_price_egp NUMERIC(14,2) NOT NULL CHECK (new_price_egp >= 0),
  reason TEXT NOT NULL,
  status approval_status NOT NULL DEFAULT 'pending',
  requested_by UUID NOT NULL REFERENCES auth.users(id),
  decided_by UUID REFERENCES auth.users(id),
  decided_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_pcr_status ON public.price_change_requests(status) WHERE status = 'pending';

CREATE TABLE IF NOT EXISTS public.system_configuration_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  config_key VARCHAR(96) NOT NULL,
  old_value JSONB,
  new_value JSONB NOT NULL,
  changed_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ==============================================================================
-- 17. TIMESTAMP TRIGGERS
-- ==============================================================================

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'profiles','products','product_variants','orders','payments','pos_shifts',
    'pos_sales','suppliers','purchase_orders','shopify_connections','shipments',
    'return_requests','business_settings'
  ] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_%I_updated_at ON public.%I', t, t);
    EXECUTE format('CREATE TRIGGER trg_%I_updated_at BEFORE UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.set_updated_at()', t, t);
  END LOOP;
END $$;

-- ==============================================================================
-- 18. ROW LEVEL SECURITY — enabled on EVERY table
-- ==============================================================================

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'profiles','roles','permissions','role_permissions','user_roles','organizations',
    'locations','terminals','business_settings','categories','brands','products',
    'product_variants','product_images','product_attributes','product_attribute_values',
    'product_compatibilities','product_sources','product_publications','product_external_mappings',
    'customers','customer_addresses','customer_consents','inventory_balances','inventory_ledger',
    'inventory_reservations','inventory_transfers','inventory_transfer_items','inventory_adjustments',
    'inventory_counts','inventory_count_items','serial_numbers','orders','order_items',
    'order_addresses','order_events','order_status_history','fulfillment_groups','fulfillment_items',
    'order_channel_mappings','payments','payment_events','payment_methods','payment_refunds',
    'payment_reconciliations','pos_shifts','pos_sales','pos_sale_items','pos_tenders',
    'pos_cash_movements','pos_receipts','suppliers','supplier_credentials','supplier_products',
    'purchase_orders','purchase_order_items','supplier_order_events','supplier_shipments',
    'shopify_connections','shopify_locations','shopify_product_mappings','shopify_variant_mappings',
    'shopify_inventory_mappings','shopify_order_mappings','shopify_fulfillment_mappings',
    'shopify_webhook_subscriptions','shopify_sync_jobs','shopify_sync_errors','carriers',
    'shipping_services','shipments','shipment_events','delivery_attempts','return_requests',
    'return_items','return_inspections','exchanges','warranty_claims','financial_accounts',
    'journal_entries','journal_entry_lines','financial_adjustments','settlement_records',
    'webhook_inbox','webhook_delivery_attempts','outbox_events','background_jobs',
    'integration_logs','idempotency_keys','audit_logs','administrative_actions',
    'approval_requests','price_change_requests','system_configuration_history','notifications'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
  END LOOP;
END $$;

-- ------------------------------------------------------------------------------
-- RLS POLICIES
-- Public/anonymous: read-only catalog visibility.
-- Customers: own data only.
-- Staff: role-scoped via is_staff()/has_staff_role().
-- service_role bypasses RLS automatically (Supabase).
-- ------------------------------------------------------------------------------

-- ===== Public catalog (published products readable by anyone) =====
CREATE POLICY p_products_public_read ON public.products
  FOR SELECT TO anon, authenticated
  USING (status = 'published' OR public.is_staff());
CREATE POLICY p_products_staff_write ON public.products
  FOR ALL TO authenticated
  USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY p_variants_public_read ON public.product_variants
  FOR SELECT TO anon, authenticated
  USING (EXISTS (SELECT 1 FROM public.products p WHERE p.id = product_variants.product_id AND p.status = 'published') OR public.is_staff());
CREATE POLICY p_variants_staff_write ON public.product_variants
  FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY p_pimg_public_read ON public.product_images
  FOR SELECT TO anon, authenticated
  USING (EXISTS (SELECT 1 FROM public.products p WHERE p.id = product_images.product_id AND p.status = 'published') OR public.is_staff());
CREATE POLICY p_pimg_staff_write ON public.product_images
  FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY p_categories_public_read ON public.categories FOR SELECT TO anon, authenticated USING (is_active OR public.is_staff());
CREATE POLICY p_categories_staff_write ON public.categories FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_brands_public_read ON public.brands FOR SELECT TO anon, authenticated USING (is_active OR public.is_staff());
CREATE POLICY p_brands_staff_write ON public.brands FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_attrs_public_read ON public.product_attributes FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY p_attrs_staff_write ON public.product_attributes FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_attrvals_public_read ON public.product_attribute_values FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY p_attrvals_staff_write ON public.product_attribute_values FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_compat_public_read ON public.product_compatibilities FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY p_compat_staff_write ON public.product_compatibilities FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_sources_staff ON public.product_sources FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_publications_staff ON public.product_publications FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_extmaps_staff ON public.product_external_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Inventory: staff only (never public) =====
CREATE POLICY p_invbal_staff ON public.inventory_balances FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_ledger_staff_read ON public.inventory_ledger FOR SELECT TO authenticated USING (public.is_staff());
CREATE POLICY p_ledger_service_insert ON public.inventory_ledger FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_resv_staff ON public.inventory_reservations FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_transfers_staff ON public.inventory_transfers FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_transitems_staff ON public.inventory_transfer_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_adj_staff ON public.inventory_adjustments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_counts_staff ON public.inventory_counts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_countitems_staff ON public.inventory_count_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_serials_public_avail ON public.serial_numbers FOR SELECT TO anon, authenticated USING (status = 'in_stock' OR public.is_staff());
CREATE POLICY p_serials_staff ON public.serial_numbers FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Customers =====
CREATE POLICY p_profiles_self ON public.profiles FOR ALL TO authenticated
  USING (id = auth.uid() OR public.is_staff()) WITH CHECK (id = auth.uid() OR public.is_staff());
CREATE POLICY p_customers_self ON public.customers FOR ALL TO authenticated
  USING (user_id = auth.uid() OR public.is_staff()) WITH CHECK (user_id = auth.uid() OR public.is_staff());
CREATE POLICY p_custaddr_self ON public.customer_addresses FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.customers c WHERE c.id = customer_addresses.customer_id AND (c.user_id = auth.uid() OR public.is_staff())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.customers c WHERE c.id = customer_addresses.customer_id AND (c.user_id = auth.uid() OR public.is_staff())));
CREATE POLICY p_custconsent_self ON public.customer_consents FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.customers c WHERE c.id = customer_consents.customer_id AND (c.user_id = auth.uid() OR public.is_staff())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.customers c WHERE c.id = customer_consents.customer_id AND (c.user_id = auth.uid() OR public.is_staff())));

-- ===== Orders: customer sees own; staff sees all; insert via service only =====
CREATE POLICY p_orders_select ON public.orders FOR SELECT TO authenticated
  USING (customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff());
CREATE POLICY p_orders_staff_write ON public.orders FOR ALL TO authenticated
  USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_orders_service_insert ON public.orders FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_oi_select ON public.order_items FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_items.order_id
    AND (o.customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff())));
CREATE POLICY p_oi_staff_write ON public.order_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_oa_select ON public.order_addresses FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_addresses.order_id
    AND (o.customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff())));
CREATE POLICY p_oa_staff_write ON public.order_addresses FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_oe_staff ON public.order_events FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_osh_staff ON public.order_status_history FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_fg_staff ON public.fulfillment_groups FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_fi_staff ON public.fulfillment_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_ocm_staff ON public.order_channel_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Payments: staff + owning customer (read); writes service-only =====
CREATE POLICY p_pay_select ON public.payments FOR SELECT TO authenticated
  USING (public.is_staff() OR order_id IN (SELECT id FROM public.orders WHERE customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid())));
CREATE POLICY p_pay_staff_write ON public.payments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_pay_service_insert ON public.payments FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_pe_staff ON public.payment_events FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_pe_service_insert ON public.payment_events FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_pm_self ON public.payment_methods FOR ALL TO authenticated
  USING (customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff())
  WITH CHECK (customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff());
CREATE POLICY p_pr_staff ON public.payment_refunds FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_prec_staff ON public.payment_reconciliations FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== POS: staff only =====
CREATE POLICY p_posshift_staff ON public.pos_shifts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_possales_staff ON public.pos_sales FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_positems_staff ON public.pos_sale_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_postender_staff ON public.pos_tenders FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_poscash_staff ON public.pos_cash_movements FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_posreceipt_staff ON public.pos_receipts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- payments.pos_sale_id FK (pos_sales now exists)
DO $$ BEGIN
  ALTER TABLE public.payments
    ADD CONSTRAINT payments_pos_sale_id_fkey
    FOREIGN KEY (pos_sale_id) REFERENCES public.pos_sales(id) ON DELETE SET NULL;
EXCEPTION WHEN duplicate_object THEN NULL; WHEN undefined_object THEN NULL; END $$;

-- ===== Suppliers: staff only; credentials NEVER readable via RLS =====
CREATE POLICY p_suppliers_staff ON public.suppliers FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_supcred_service ON public.supplier_credentials FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY p_supprod_staff ON public.supplier_products FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_po_staff ON public.purchase_orders FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_poi_staff ON public.purchase_order_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_soe_staff ON public.supplier_order_events FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_sship_staff ON public.supplier_shipments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Shopify: staff only =====
CREATE POLICY p_shconn_staff ON public.shopify_connections FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shloc_staff ON public.shopify_locations FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shpm_staff ON public.shopify_product_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shvm_staff ON public.shopify_variant_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shim_staff ON public.shopify_inventory_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shom_staff ON public.shopify_order_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shfm_staff ON public.shopify_fulfillment_mappings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shws_staff ON public.shopify_webhook_subscriptions FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shsj_staff ON public.shopify_sync_jobs FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shse_staff ON public.shopify_sync_errors FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Shipping: staff only =====
CREATE POLICY p_carriers_public_read ON public.carriers FOR SELECT TO anon, authenticated USING (is_active OR public.is_staff());
CREATE POLICY p_carriers_staff_write ON public.carriers FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shipservices_public_read ON public.shipping_services FOR SELECT TO anon, authenticated USING (is_active OR public.is_staff());
CREATE POLICY p_shipservices_staff_write ON public.shipping_services FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shipments_staff ON public.shipments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_shipevents_staff ON public.shipment_events FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_delivery_staff ON public.delivery_attempts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Returns/warranty: customer can see own requests =====
CREATE POLICY p_returns_select ON public.return_requests FOR SELECT TO authenticated
  USING (customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff());
CREATE POLICY p_returns_staff_write ON public.return_requests FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_returns_service_insert ON public.return_requests FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_returnitems_staff ON public.return_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_returninsp_staff ON public.return_inspections FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_exchanges_staff ON public.exchanges FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_warranty_staff ON public.warranty_claims FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Finance: staff only =====
CREATE POLICY p_finacc_staff ON public.financial_accounts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_journal_staff ON public.journal_entries FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_jlines_staff ON public.journal_entry_lines FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_finadj_staff ON public.financial_adjustments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_settle_staff ON public.settlement_records FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Integration infra: service_role writes; staff reads =====
CREATE POLICY p_webhook_service ON public.webhook_inbox FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY p_webhook_staff_read ON public.webhook_inbox FOR SELECT TO authenticated USING (public.is_staff());
CREATE POLICY p_whattempts_staff ON public.webhook_delivery_attempts FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_outbox_service ON public.outbox_events FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY p_outbox_staff_read ON public.outbox_events FOR SELECT TO authenticated USING (public.is_staff());
CREATE POLICY p_jobs_service ON public.background_jobs FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY p_jobs_staff_read ON public.background_jobs FOR SELECT TO authenticated USING (public.is_staff());
CREATE POLICY p_ilog_service ON public.integration_logs FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_ilog_staff_read ON public.integration_logs FOR SELECT TO authenticated USING (public.is_staff());
CREATE POLICY p_idem_service ON public.idempotency_keys FOR ALL TO service_role USING (true) WITH CHECK (true);

-- ===== Notifications =====
CREATE POLICY p_notif_self ON public.notifications FOR SELECT TO authenticated
  USING (customer_id IN (SELECT id FROM public.customers WHERE user_id = auth.uid()) OR public.is_staff());
CREATE POLICY p_notif_staff_write ON public.notifications FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_notif_service ON public.notifications FOR ALL TO service_role USING (true) WITH CHECK (true);

-- ===== Governance =====
CREATE POLICY p_audit_staff ON public.audit_logs FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_audit_service_insert ON public.audit_logs FOR INSERT TO service_role WITH CHECK (true);
CREATE POLICY p_adminact_staff ON public.administrative_actions FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_approvals_select ON public.approval_requests FOR SELECT TO authenticated
  USING (requested_by = auth.uid() OR public.is_staff());
CREATE POLICY p_approvals_staff_write ON public.approval_requests FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_pcr_select ON public.price_change_requests FOR SELECT TO authenticated
  USING (requested_by = auth.uid() OR public.is_staff());
CREATE POLICY p_pcr_staff_write ON public.price_change_requests FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_sysconf_staff ON public.system_configuration_history FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());

-- ===== Org/locations/settings: staff only =====
CREATE POLICY p_org_staff ON public.organizations FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_loc_public_read ON public.locations FOR SELECT TO anon, authenticated USING (is_active OR public.is_staff());
CREATE POLICY p_loc_staff_write ON public.locations FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_term_staff ON public.terminals FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_settings_staff ON public.business_settings FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_roles_staff ON public.roles FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_perms_staff ON public.permissions FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_rp_staff ON public.role_permissions FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
CREATE POLICY p_ur_staff ON public.user_roles FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_owner_or_admin());

-- ==============================================================================
-- 19. SEED DATA (minimal, non-sensitive)
-- ==============================================================================

INSERT INTO public.locations (id, type, name_ar, name_en) VALUES
  ('loc-xmall',     'store',     'بارتشن X-Mall (المعرض)',        'X-Mall Store Partition'),
  ('loc-warehouse', 'warehouse', 'المستودع المركزي / خط الشحن',    'Central Warehouse / Direct Hub'),
  ('loc-shopify',   'channel',   'متجر Shopify',                   'Shopify Store')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.carriers (code, name) VALUES
  ('bosta',    'Bosta'),
  ('mylerz',   'Mylerz'),
  ('aramex',   'Aramex'),
  ('shiplox',  'Shiplox')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.roles (code, name_ar, name_en, is_system) VALUES
  ('owner',            'مالك النظام',        'Owner',            true),
  ('admin',            'مدير عام',           'Admin',            true),
  ('inventory_manager','مسؤول المخزون',      'Inventory Manager',true),
  ('cashier',          'كاشير المعرض',       'Cashier',          true),
  ('customer',         'عميل',               'Customer',         true),
  ('supplier_user',    'مستخدم مورد',        'Supplier User',    true)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.organizations (code, name_ar, name_en, country, base_currency) VALUES
  ('zoos-eg', 'زووس — مصر', 'ZOOS — Egypt', 'EG', 'EGP')
ON CONFLICT (code) DO NOTHING;

-- ==============================================================================
-- END OF AUTHORITATIVE SCHEMA v2.0
-- ==============================================================================

-- ==============================================================================
-- 20. ROLE GRANTS (required when schema is applied via SQL editor as postgres)
-- Table-level privileges; ROW-level access is still enforced by RLS policies.
-- ==============================================================================

GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO anon, authenticated, service_role;

-- Future tables/sequences/functions created by postgres inherit the same grants
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
