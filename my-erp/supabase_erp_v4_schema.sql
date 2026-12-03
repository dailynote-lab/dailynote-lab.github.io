-- ==========================================================================
-- 부대토목 ERP v4 — 정규화 스키마 (멀티테넌시 · 현장 · 출력일보 · 자재/거래명세서 · 안전서류)
-- --------------------------------------------------------------------------
-- 대상   : Supabase (PostgreSQL 15+), GitHub Pages 정적 PWA + anon key + RLS
-- 설계   : 2026-12-03 Claude.ai 외부 검토 반영본
--          (documents/erp_v4_claude_review.md — 수용 21 · 부분 수용 2 · 반박 1)
--
-- 실행 순서 (Supabase 대시보드 → SQL Editor)
--   1) 아래 SQL 전체를 한 번에 실행 (여러 번 실행해도 안전)
--   2) 앱(my-erp) → 메뉴 → "🔗 v4 테이블 연결"에서 테넌트 UUID를 넣고 사용 ON
--      · 테넌트가 없으면 아래 8-1) select public.create_tenant('회사명'); 을 먼저 실행
--   3) 같은 화면에서 동료·가족을 초대: select public.invite_member('<tenant>', 'a@b.com', 'manager');
--      → 그 사람이 같은 프로젝트에 가입하면 accept_invites() 가 스스로 연결합니다
--
-- v3 와의 관계
--   · v3 테이블(erp_work_data / erp_family_data / erp_private_data, erp_members)은
--     손대지 않습니다. 지금 쓰는 클라우드 공유는 그대로 동작합니다.
--   · v4 는 "회사(테넌트) 단위 격리"용 정규화 테이블이고, 앱은 저장할 때마다
--     v4 가 켜져 있으면 같은 기록을 v4 RPC 로도 밀어 넣습니다(로컬 우선, 서버는 보조).
--   · 개인 가계부(erp_family_data)는 계속 사적 공간입니다. 상품화(다른 회사에 판매) 시점에는
--     프로젝트 자체를 분리하는 것을 권장합니다(검토 의견 수용).
--
-- 보안 원칙
--   · anon(publishable) 키만 브라우저에 들어갑니다. service_role 키는 절대 넣지 않습니다.
--   · 쓰기 권한은 "tenant_id 를 아는가"가 아니라 "그 테넌트의 멤버인가 + 역할이 무엇인가"로
--     판단합니다(검토 지적 1: SELECT/INSERT/UPDATE/DELETE 별도 정책).
--   · tenant_members 를 조회하는 정책은 무한 재귀를 피하려고 security definer 헬퍼
--     (is_member / has_role / can_access_site)만 씁니다(검토 지적 3).
--   · 자식 테이블은 (tenant_id, 부모_id) 복합 FK 로 부모와 tenant 가 어긋나지 않게 강제합니다(지적 4).
--   · 초대 바인딩(user_id)과 역할 변경은 클라이언트 UPDATE 로 불가능하고 RPC/트리거에서만 됩니다(지적 2).
--   · 금액은 원 단위 bigint, 수량은 numeric(12,3). float 없음(지적 7).
--   · 확정(confirmed) 이후 수정 불가 + 합계는 트리거가 재계산해 스냅샷으로 남깁니다(지적 8·9).
-- ==========================================================================

create extension if not exists pgcrypto;

-- --------------------------------------------------------------------------
-- 0. updated_at 자동 갱신
-- --------------------------------------------------------------------------
create or replace function public.erp_touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- ==========================================================================
-- 1. 테넌트 · 멤버
-- ==========================================================================

-- 1-1) tenants — 회사(또는 개인 사업장) 단위 격리의 뿌리
create table if not exists public.tenants (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(btrim(name)) between 1 and 80),
  biz_no      text check (biz_no is null or length(biz_no) <= 20),
  plan        text not null default 'free' check (plan in ('free', 'pro')),
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
comment on table public.tenants is 'ERP 테넌트 — 회사 단위. 모든 업무 데이터가 tenant_id 로 격리됩니다.';

-- 1-2) tenant_members — 초대 · 역할 · 바인딩
--      user_id 가 null 인 동안은 "아직 가입 전 초대". 첫 로그인/가입 확인 시 서버가 채웁니다.
create table if not exists public.tenant_members (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid not null references public.tenants(id) on delete cascade,
  user_id      uuid references auth.users(id) on delete set null,
  email        text not null check (position('@' in email) > 1 and length(email) <= 120),
  role         text not null default 'viewer' check (role in ('owner', 'admin', 'manager', 'viewer')),
  status       text not null default 'invited' check (status in ('invited', 'active', 'suspended')),
  invited_by   uuid references auth.users(id) on delete set null,
  expires_at   timestamptz,
  accepted_at  timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (tenant_id, id)
);
comment on column public.tenant_members.email is '항상 lower() 로 저장합니다(검토 지적 2). 초대 매칭에만 씁니다.';
comment on column public.tenant_members.status is 'invited: 초대됨(미가입) / active: 사용중 / suspended: 정지';

-- 대소문자만 다른 중복 초대 방지
create unique index if not exists tenant_members_email_uq
  on public.tenant_members (tenant_id, lower(email));
-- 한 사람이 같은 테넌트에 두 번 바인딩되지 않게
create unique index if not exists tenant_members_user_uq
  on public.tenant_members (tenant_id, user_id)
  where user_id is not null;

-- 1-3) member_sites — 현장 단위 권한 (site_ids jsonb 대신 연결 테이블, 검토 지적 1·A)
--      행이 없으면 "제한 없음(테넌트 전체 현장)"이고, 행이 있으면 그 현장만 보입니다.
create table if not exists public.member_sites (
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  member_id  uuid not null,
  site_id    uuid not null,
  primary key (member_id, site_id),
  foreign key (tenant_id, member_id) references public.tenant_members(tenant_id, id) on delete cascade
);

-- ==========================================================================
-- 2. 현장 · 공종 단가
-- ==========================================================================

create table if not exists public.sites (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  name        text not null check (length(btrim(name)) between 1 and 120),
  code        text check (code is null or length(code) <= 40),
  client_name text,
  start_date  date,
  end_date    date,
  status      text not null default 'active' check (status in ('active', 'paused', 'closed')),
  memo        text,
  created_by  uuid default auth.uid(),
  updated_by  uuid,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz,
  unique (tenant_id, id),
  unique (tenant_id, name)
);

-- 공종 · 기본단가 마스터 (검토 지적 18: 상품화 시 필수)
create table if not exists public.cost_codes (
  id            uuid primary key default gen_random_uuid(),
  tenant_id     uuid not null references public.tenants(id) on delete cascade,
  trade         text not null check (length(btrim(trade)) between 1 and 60),
  unit          text not null default '공수',
  default_rate  bigint not null default 0 check (default_rate >= 0),
  active        boolean not null default true,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (tenant_id, trade)
);

-- ==========================================================================
-- 3. 출력일보
--    · id 는 클라이언트가 만든 uuid(crypto.randomUUID) — 오프라인 입력 후 그대로 올립니다(지적 13)
--    · 부모(일보) + 자식(공종 줄)은 RPC 한 번으로 트랜잭션 저장(지적 14)
-- ==========================================================================

create table if not exists public.daily_reports (
  id            uuid primary key,
  tenant_id     uuid not null references public.tenants(id) on delete cascade,
  site_id       uuid not null,
  work_date     date not null,
  content       text,
  equip         text,
  weather       text,
  safety        text,
  status        text not null default 'draft' check (status in ('draft', 'confirmed', 'void')),
  version       integer not null default 1,
  -- 확정 시점 스냅샷(트리거가 공종 줄에서 재계산)
  total_crew    integer not null default 0,
  total_md      numeric(12,2) not null default 0,
  labor_cost    bigint not null default 0,
  confirmed_at  timestamptz,
  confirmed_by  uuid,
  created_by    uuid default auth.uid(),
  updated_by    uuid,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  deleted_at    timestamptz,
  unique (tenant_id, id),
  unique (tenant_id, site_id, work_date),          -- 하루에 현장별 일보 1장(지적 11)
  foreign key (tenant_id, site_id) references public.sites(tenant_id, id) on delete cascade
);
comment on column public.daily_reports.version is '낙관적 잠금용. RPC 는 기대 version 과 다르면 40001 로 거절합니다(지적 15).';

create table if not exists public.daily_workforce (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null,
  report_id   uuid not null,
  trade       text not null check (length(btrim(trade)) between 1 and 60),
  headcount   integer not null default 0 check (headcount between 0 and 999),
  man_days    numeric(6,2) not null default 1 check (man_days > 0),
  unit_price  bigint not null default 0 check (unit_price >= 0),   -- 입력 시점 단가 스냅샷(지적 10)
  labor_cost  bigint generated always as (((round(headcount * man_days * unit_price))::bigint)) stored,
  sort_no     integer not null default 0,
  created_at  timestamptz not null default now(),
  foreign key (tenant_id, report_id) references public.daily_reports(tenant_id, id) on delete cascade
);
comment on column public.daily_workforce.unit_price is '공종 마스터를 참조하지 않고 입력 당시 값을 그대로 저장합니다. 단가가 바뀌어도 과거 일보 금액이 변하지 않습니다.';

create index if not exists daily_reports_site_idx on public.daily_reports (tenant_id, site_id, work_date desc);
create index if not exists daily_workforce_report_idx on public.daily_workforce (tenant_id, report_id);

-- ==========================================================================
-- 4. 거래처 · 거래명세서 · 세금계산서
-- ==========================================================================

create table if not exists public.partners (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  name        text not null check (length(btrim(name)) between 1 and 120),
  biz_no      text check (biz_no is null or length(biz_no) <= 20),
  owner_name  text,
  tel         text,
  memo        text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz,
  unique (tenant_id, id),
  unique (tenant_id, name)
);

create table if not exists public.invoices (
  id             uuid primary key,
  tenant_id      uuid not null references public.tenants(id) on delete cascade,
  site_id        uuid,
  partner_id     uuid,
  doc_type       text not null default '거래명세서' check (doc_type in ('거래명세서', '전자세금계산서', '기타')),
  invoice_no     text,
  invoice_date   date not null default current_date,
  status         text not null default 'draft' check (status in ('draft', 'confirmed', 'void')),
  memo           text,
  -- 금액: 원 단위 bigint, 세액 규칙은 rounding_rule 스냅샷(지적 7·C-2)
  supply_total   bigint not null default 0,
  vat_calc       bigint not null default 0,     -- 공급가액 합계 × 10% (규칙 적용)
  vat_issued     bigint,                        -- 문서에 적힌 실제 세액(없으면 null)
  vat_final      bigint not null default 0,     -- 실제 반영 세액
  vat_adjust     bigint not null default 0,     -- vat_final - vat_calc
  total_amount   bigint not null default 0,
  rounding_rule  text not null default 'floor' check (rounding_rule in ('floor', 'round', 'ceil')),
  needs_review   boolean not null default false, -- |조정액| > 10원이면 true(확정 전 확인)
  version        integer not null default 1,
  confirmed_at   timestamptz,
  confirmed_by   uuid,
  created_by     uuid default auth.uid(),
  updated_by     uuid,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  deleted_at     timestamptz,
  unique (tenant_id, id),
  foreign key (tenant_id, site_id) references public.sites(tenant_id, id) on delete set null (site_id),
  foreign key (tenant_id, partner_id) references public.partners(tenant_id, id) on delete set null (partner_id)
);
comment on column public.invoices.vat_issued is 'Source of Truth 는 거래처가 발행한 문서의 세액입니다. 내 계산(vat_calc)과 다르면 vat_adjust 로 남깁니다.';

create unique index if not exists invoices_no_uq
  on public.invoices (tenant_id, partner_id, invoice_no)
  where invoice_no is not null and deleted_at is null and partner_id is not null;

create table if not exists public.invoice_items (
  id             uuid primary key default gen_random_uuid(),
  tenant_id      uuid not null,
  invoice_id     uuid not null,
  item_name      text not null default '' check (length(item_name) <= 120),
  spec           text check (spec is null or length(spec) <= 120),
  unit           text default 'EA',
  qty            numeric(12,3) not null default 0 check (qty >= 0),
  unit_price     bigint not null default 0 check (unit_price >= 0),
  supply_amount  bigint generated always as (((round(qty * unit_price))::bigint)) stored,
  sort_no        integer not null default 0,
  created_at     timestamptz not null default now(),
  foreign key (tenant_id, invoice_id) references public.invoices(tenant_id, id) on delete cascade
);
comment on column public.invoice_items.supply_amount is '수량 × 단가를 원 단위로 반올림한 값. 품목별 세액은 저장하지 않고 문서 합계 기준으로 계산합니다.';

create index if not exists invoice_items_invoice_idx on public.invoice_items (tenant_id, invoice_id);
create index if not exists invoices_site_idx on public.invoices (tenant_id, site_id, invoice_date desc);

-- ==========================================================================
-- 5. 현장 서류 · 안전 체크리스트
--    · 조회·알림에 쓰는 값(제출일·회신일·상태·구분)은 컬럼으로, 양식 본문은 payload jsonb(지적 17)
-- ==========================================================================

create table if not exists public.site_docs (
  id             uuid primary key default gen_random_uuid(),
  tenant_id      uuid not null references public.tenants(id) on delete cascade,
  site_id        uuid,
  doc_type       text not null default '안전서류',
  doc_key        text,                        -- 표준 항목 키(work-plan, risk, ppe, msds …)
  title          text not null default '' check (length(title) <= 160),
  status         text not null default 'plan' check (status in ('plan', 'doing', 'sent', 'waiting', 'done', 'void')),
  due_date       date,
  sent_at        date,
  reply_at       date,
  recipient      text,
  schema_version integer not null default 1,
  payload        jsonb not null default '{}'::jsonb,
  file_path      text,
  created_by     uuid default auth.uid(),
  updated_by     uuid,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  deleted_at     timestamptz,
  unique (tenant_id, id),
  foreign key (tenant_id, site_id) references public.sites(tenant_id, id) on delete set null
);
create index if not exists site_docs_site_idx on public.site_docs (tenant_id, site_id, status);

-- ==========================================================================
-- 6. 트리거 — 합계 재계산 · 확정 잠금 · 멤버 보호
-- ==========================================================================

-- 6-1) 일보 합계(인원·공수·노무비) 재계산: 공종 줄이 바뀔 때마다 부모를 갱신
create or replace function public.erp_daily_rollup()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_report uuid;
  v_crew int; v_md numeric(12,2); v_cost bigint;
begin
  if tg_op = 'DELETE' then
    v_tenant := old.tenant_id; v_report := old.report_id;
  else
    v_tenant := new.tenant_id; v_report := new.report_id;
  end if;

  select coalesce(sum(headcount), 0)::int,
         coalesce(sum(headcount * man_days), 0)::numeric(12,2),
         coalesce(sum(labor_cost), 0)::bigint
    into v_crew, v_md, v_cost
    from public.daily_workforce
   where tenant_id = v_tenant and report_id = v_report;

  perform set_config('erp.rollup', '1', true);
  update public.daily_reports
     set total_crew = v_crew, total_md = v_md, labor_cost = v_cost
   where tenant_id = v_tenant and id = v_report;
  perform set_config('erp.rollup', '0', true);
  return null;
end $$;

drop trigger if exists trg_daily_rollup on public.daily_workforce;
create trigger trg_daily_rollup
  after insert or update or delete on public.daily_workforce
  for each row execute function public.erp_daily_rollup();

-- 6-2) 확정된 일보 잠금 (확정 취소는 관리자 이상만: RPC confirm_daily_report)
create or replace function public.erp_guard_daily_update()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if coalesce(current_setting('erp.rollup', true), '0') = '1' then
    return new;
  end if;
  if old.status = 'confirmed' and new.status = 'confirmed' then
    raise exception '확정된 일보는 수정할 수 없습니다. 확정을 취소한 뒤 수정하세요.'
      using errcode = '40001';
  end if;
  if new.status = 'confirmed' and not public.has_role(old.tenant_id, array['owner', 'admin', 'manager']) then
    raise exception '확정 권한이 없습니다' using errcode = '42501';
  end if;
  new.updated_by := auth.uid();
  return new;
end $$;

drop trigger if exists trg_daily_guard on public.daily_reports;
create trigger trg_daily_guard
  before update on public.daily_reports
  for each row execute function public.erp_guard_daily_update();

-- 6-3) 명세서 세액·합계 재계산 (공급가액 합계 기준, 품목별 세액 합산 아님)
create or replace function public.erp_invoice_math()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_calc bigint;
begin
  v_calc := case new.rounding_rule
              when 'ceil'  then ceil(coalesce(new.supply_total, 0) * 0.10)::bigint
              when 'round' then round(coalesce(new.supply_total, 0) * 0.10)::bigint
              else floor(coalesce(new.supply_total, 0) * 0.10)::bigint
            end;
  new.vat_calc     := v_calc;
  new.vat_final    := coalesce(new.vat_issued, v_calc);
  new.vat_adjust   := new.vat_final - v_calc;
  new.total_amount := coalesce(new.supply_total, 0) + new.vat_final;
  new.needs_review := (abs(new.vat_adjust) > 10);
  if tg_op = 'UPDATE' then
    if old.status = 'confirmed' and new.status = 'confirmed'
       and coalesce(current_setting('erp.rollup', true), '0') <> '1' then
      if new.supply_total <> old.supply_total
         or new.vat_issued is distinct from old.vat_issued
         or new.rounding_rule <> old.rounding_rule then
        raise exception '확정된 거래명세서의 금액은 바꿀 수 없습니다. 확정을 취소한 뒤 수정하세요.'
          using errcode = '40001';
      end if;
    end if;
  end if;
  new.updated_by := coalesce(auth.uid(), new.updated_by);
  return new;
end $$;

drop trigger if exists trg_invoice_math on public.invoices;
create trigger trg_invoice_math
  before insert or update on public.invoices
  for each row execute function public.erp_invoice_math();

-- 6-4) 품목 줄이 바뀌면 부모 공급가액 합계 재계산 → 6-3 이 세액·합계를 다시 계산
create or replace function public.erp_invoice_rollup()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_inv uuid;
  v_supply bigint;
begin
  if tg_op = 'DELETE' then
    v_tenant := old.tenant_id; v_inv := old.invoice_id;
  else
    v_tenant := new.tenant_id; v_inv := new.invoice_id;
  end if;

  select coalesce(sum(supply_amount), 0)::bigint into v_supply
    from public.invoice_items
   where tenant_id = v_tenant and invoice_id = v_inv;

  perform set_config('erp.rollup', '1', true);
  update public.invoices set supply_total = v_supply
   where tenant_id = v_tenant and id = v_inv;
  perform set_config('erp.rollup', '0', true);
  return null;
end $$;

drop trigger if exists trg_invoice_rollup on public.invoice_items;
create trigger trg_invoice_rollup
  after insert or update or delete on public.invoice_items
  for each row execute function public.erp_invoice_rollup();

-- 6-5) 멤버 보호 — user_id 바인딩·역할 변경은 RPC 전용(검토 지적 2)
create or replace function public.erp_guard_member_update()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.user_id is distinct from old.user_id
     and coalesce(current_setting('erp.allow_bind', true), '0') <> '1' then
    raise exception '초대 수락은 accept_invites() 로만 처리됩니다' using errcode = '42501';
  end if;
  if new.role is distinct from old.role
     and coalesce(current_setting('erp.allow_role_change', true), '0') <> '1' then
    raise exception '역할 변경은 set_member_role() 로만 처리됩니다' using errcode = '42501';
  end if;
  if old.role = 'owner' and new.role <> 'owner' then
    raise exception 'owner 는 다른 owner 가 지정한 경우에만 바꿀 수 있습니다' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists trg_member_guard on public.tenant_members;
create trigger trg_member_guard
  before update on public.tenant_members
  for each row execute function public.erp_guard_member_update();

-- updated_at 자동 갱신
do $$
declare t text;
begin
  foreach t in array array['tenants','tenant_members','sites','cost_codes','daily_reports','partners','invoices','site_docs']
  loop
    execute format('drop trigger if exists trg_touch_%1$s on public.%1$I', t);
    execute format('create trigger trg_touch_%1$s before update on public.%1$I
                    for each row execute function public.erp_touch_updated_at()', t);
  end loop;
end $$;

-- ==========================================================================
-- 7. RLS 헬퍼 (security definer + search_path 고정 → 정책 재귀 방지)
-- ==========================================================================

create or replace function public.erp_current_email()
returns text
language sql
stable
as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''))
$$;

-- 7-1) 이 테넌트의 멤버인가? (가입 전 초대 행도 만료 전이면 인정 — 첫 로그인 전에도 본인 것만 보이게)
create or replace function public.is_member(p_tenant uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
      from public.tenant_members m
     where m.tenant_id = p_tenant
       and m.status in ('active', 'invited')
       and (
         m.user_id = auth.uid()
         or (m.user_id is null
             and lower(m.email) = public.erp_current_email()
             and (m.expires_at is null or m.expires_at > now()))
       )
  );
$$;

-- 7-2) 역할 검사
create or replace function public.has_role(p_tenant uuid, p_roles text[])
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
      from public.tenant_members m
     where m.tenant_id = p_tenant
       and m.status = 'active'
       and m.role = any (p_roles)
       and (
         m.user_id = auth.uid()
         or (m.user_id is null and lower(m.email) = public.erp_current_email())
       )
  );
$$;

-- 7-3) 이 멤버가 현장 제한(member_sites)을 갖고 있는가
create or replace function public.member_scoped(p_tenant uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
      from public.member_sites ms
      join public.tenant_members m on m.id = ms.member_id and m.tenant_id = ms.tenant_id
     where ms.tenant_id = p_tenant
       and (
         m.user_id = auth.uid()
         or (m.user_id is null and lower(m.email) = public.erp_current_email())
       )
  );
$$;

-- 7-4) 현장 접근 — 멤버이고 (관리자이거나 / 현장 제한이 없거나 / 그 현장이 허용됨)
create or replace function public.can_access_site(p_tenant uuid, p_site uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select public.is_member(p_tenant)
     and (
       public.has_role(p_tenant, array['owner', 'admin', 'manager'])
       or not public.member_scoped(p_tenant)
       or exists (
            select 1
              from public.member_sites ms
              join public.tenant_members m on m.id = ms.member_id and m.tenant_id = ms.tenant_id
             where ms.tenant_id = p_tenant
               and ms.site_id = p_site
               and (
                 m.user_id = auth.uid()
                 or (m.user_id is null and lower(m.email) = public.erp_current_email())
               )
          )
     );
$$;

-- ==========================================================================
-- 8. RPC — 쓰기는 반드시 이 함수들로 (트랜잭션 · 권한 · 잠금)
-- ==========================================================================

-- 8-1) 테넌트 만들기 + 나를 owner 로
create or replace function public.create_tenant(p_name text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_tid uuid;
begin
  if v_uid is null then
    raise exception '로그인이 필요합니다' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_name, ''))) < 1 then
    raise exception '회사명을 입력하세요' using errcode = '22023';
  end if;
  insert into public.tenants (name, created_by) values (btrim(p_name), v_uid) returning id into v_tid;
  perform set_config('erp.allow_role_change', '1', true);
  insert into public.tenant_members (tenant_id, user_id, email, role, status, accepted_at)
  values (v_tid, v_uid, public.erp_current_email(), 'owner', 'active', now());
  perform set_config('erp.allow_role_change', '0', true);
  return v_tid;
end $$;

-- 8-2) 초대(가입 전) — 이메일·역할·현장 제한
create or replace function public.invite_member(
  p_tenant uuid,
  p_email text,
  p_role text default 'viewer',
  p_site_ids uuid[] default array[]::uuid[],
  p_days integer default 14
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_mid uuid;
  v_email text := lower(btrim(coalesce(p_email, '')));
begin
  if not public.has_role(p_tenant, array['owner', 'admin']) then
    raise exception '초대 권한이 없습니다' using errcode = '42501';
  end if;
  if position('@' in v_email) <= 1 then
    raise exception '이메일 형식이 아닙니다' using errcode = '22023';
  end if;
  if p_role not in ('admin', 'manager', 'viewer') then
    raise exception '역할은 admin·manager·viewer 중 하나입니다' using errcode = '22023';
  end if;

  perform set_config('erp.allow_role_change', '1', true);
  insert into public.tenant_members (tenant_id, email, role, status, invited_by, expires_at)
  values (p_tenant, v_email, p_role, 'invited', auth.uid(), now() + make_interval(days => greatest(p_days, 1)))
  on conflict (tenant_id, lower(email)) do update
     set role = excluded.role,
         invited_by = excluded.invited_by,
         expires_at = excluded.expires_at,
         status = case when public.tenant_members.user_id is null then 'invited' else 'active' end
  returning id into v_mid;

  delete from public.member_sites where member_id = v_mid;
  if array_length(p_site_ids, 1) is not null then
    insert into public.member_sites (tenant_id, member_id, site_id)
    select p_tenant, v_mid, s.id
      from public.sites s
     where s.tenant_id = p_tenant and s.id = any (p_site_ids);
  end if;
  perform set_config('erp.allow_role_change', '0', true);
  return v_mid;
end $$;

-- 8-3) 역할 변경 (owner 는 owner 만)
create or replace function public.set_member_role(p_member uuid, p_role text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_owner boolean;
begin
  select tenant_id into v_tenant from public.tenant_members where id = p_member;
  if v_tenant is null then
    raise exception '멤버를 찾을 수 없습니다' using errcode = '22023';
  end if;
  if not public.has_role(v_tenant, array['owner', 'admin']) then
    raise exception '역할 변경 권한이 없습니다' using errcode = '42501';
  end if;
  if p_role not in ('owner', 'admin', 'manager', 'viewer') then
    raise exception '알 수 없는 역할입니다' using errcode = '22023';
  end if;
  v_owner := exists (
    select 1 from public.tenant_members
     where tenant_id = v_tenant and user_id = auth.uid() and role = 'owner'
  );
  if p_role = 'owner' and not v_owner then
    raise exception 'owner 임명은 owner 만 할 수 있습니다' using errcode = '42501';
  end if;

  perform set_config('erp.allow_role_change', '1', true);
  update public.tenant_members set role = p_role where id = p_member;
  perform set_config('erp.allow_role_change', '0', true);
end $$;

-- 8-4) 첫 로그인 후 초대 수락 — 인자는 받지 않습니다(위조 방지, 검토 C-3)
create or replace function public.accept_invites()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_email text := public.erp_current_email();
  v_n integer := 0;
begin
  if v_uid is null or v_email = '' then
    return 0;
  end if;
  perform set_config('erp.allow_bind', '1', true);
  update public.tenant_members m
     set user_id = v_uid, status = 'active', accepted_at = now(), updated_at = now()
   where m.user_id is null
     and m.status = 'invited'
     and lower(m.email) = v_email
     and (m.expires_at is null or m.expires_at > now())
     and not exists (
           select 1 from public.tenant_members x
            where x.tenant_id = m.tenant_id and x.user_id = v_uid
         );
  get diagnostics v_n = row_count;
  perform set_config('erp.allow_bind', '0', true);
  return v_n;
end $$;

-- 8-5) 가입 트리거 — 이미 확인된 이메일이면 가입 즉시 바인딩(검토 C-3 권장 A)
--      Supabase 에서 auth.users 트리거 생성 권한이 없으면 이 블록만 건너뜁니다.
do $$
begin
  begin
    create or replace function public.erp_bind_invites_on_signup()
    returns trigger
    language plpgsql
    security definer
    set search_path = public, pg_temp
    as $fn$
    declare
      v_email text := lower(coalesce(new.email, ''));
    begin
      if v_email = '' then return new; end if;
      if new.email_confirmed_at is null then return new; end if;
      perform set_config('erp.allow_bind', '1', true);
      update public.tenant_members m
         set user_id = new.id, status = 'active', accepted_at = now(), updated_at = now()
       where m.user_id is null
         and m.status = 'invited'
         and lower(m.email) = v_email
         and (m.expires_at is null or m.expires_at > now())
         and not exists (
               select 1 from public.tenant_members x
                where x.tenant_id = m.tenant_id and x.user_id = new.id
             );
      perform set_config('erp.allow_bind', '0', true);
      return new;
    end $fn$;

    drop trigger if exists trg_bind_invites_signup on auth.users;
    create trigger trg_bind_invites_signup
      after insert or update of email_confirmed_at on auth.users
      for each row execute function public.erp_bind_invites_on_signup();
  exception when insufficient_privilege or undefined_table then
    raise notice 'auth.users 트리거를 만들지 못했습니다(권한). accept_invites() 만으로도 동작합니다.';
  end;
end $$;

-- 8-6) 출력일보 저장 — 부모+자식 원자 저장, 낙관적 잠금(검토 지적 14·15)
--   p 예시:
--   {"id":"<uuid>","tenant_id":"<uuid>","site_id":"<uuid>","work_date":"2026-12-03",
--    "content":"...", "equip":"...", "weather":"맑음", "safety":"...", "version":3,
--    "workforce":[{"id":"<uuid>","trade":"철근공","headcount":4,"man_days":1,"unit_price":210000}]}
create or replace function public.save_daily_report(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid := (p ->> 'tenant_id')::uuid;
  v_site uuid := (p ->> 'site_id')::uuid;
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_date date := coalesce((p ->> 'work_date')::date, current_date);
  v_base integer := coalesce((p ->> 'version')::integer, 0);
  v_status text := coalesce(p ->> 'status', 'draft');
  v_cur record;
begin
  if v_tenant is null then
    raise exception 'tenant_id 가 없습니다' using errcode = '22023';
  end if;
  if not public.has_role(v_tenant, array['owner', 'admin', 'manager']) then
    raise exception '일보를 저장할 권한이 없습니다' using errcode = '42501';
  end if;
  if not public.can_access_site(v_tenant, v_site) then
    raise exception '이 현장에 대한 권한이 없습니다' using errcode = '42501';
  end if;

  select id, status, version into v_cur
    from public.daily_reports where tenant_id = v_tenant and id = v_id;

  if found then
    if v_cur.status = 'confirmed' then
      raise exception '확정된 일보입니다. 확정을 취소한 뒤 수정하세요' using errcode = '40001';
    end if;
    if v_cur.version <> v_base then
      raise exception '다른 기기에서 먼저 수정했습니다(서버 %, 내 %). 새로 고친 뒤 다시 저장하세요', v_cur.version, v_base
        using errcode = '40001';
    end if;
    update public.daily_reports
       set site_id = v_site,
           work_date = v_date,
           content = p ->> 'content',
           equip = p ->> 'equip',
           weather = p ->> 'weather',
           safety = p ->> 'safety',
           status = case when v_status = 'void' then 'void' else status end,
           version = version + 1,
           updated_by = auth.uid()
     where tenant_id = v_tenant and id = v_id;
  else
    insert into public.daily_reports (id, tenant_id, site_id, work_date, content, equip, weather, safety, status, version, created_by, updated_by)
    values (v_id, v_tenant, v_site, v_date, p ->> 'content', p ->> 'equip', p ->> 'weather', p ->> 'safety',
            case when v_status in ('draft', 'confirmed') then 'draft' else v_status end, 1, auth.uid(), auth.uid());
  end if;

  delete from public.daily_workforce where tenant_id = v_tenant and report_id = v_id;
  insert into public.daily_workforce (id, tenant_id, report_id, trade, headcount, man_days, unit_price, sort_no)
  select coalesce((x ->> 'id')::uuid, gen_random_uuid()),
         v_tenant, v_id,
         coalesce(nullif(btrim(x ->> 'trade'), ''), '인부'),
         greatest(coalesce((x ->> 'headcount')::integer, 0), 0),
         greatest(coalesce((x ->> 'man_days')::numeric, 1), 0.01),
         greatest(coalesce((x ->> 'unit_price')::bigint, 0), 0),
         (ord - 1)::integer
    from jsonb_array_elements(coalesce(p -> 'workforce', '[]'::jsonb)) with ordinality as t(x, ord);

  return v_id;
end $$;

-- 8-7) 거래명세서 저장 — 부모+품목 원자 저장
--   p 예시:
--   {"id":"<uuid>","tenant_id":"...","site_id":"...","partner_id":"...",
--    "doc_type":"거래명세서","invoice_no":"2026-12-01","invoice_date":"2026-12-01",
--    "rounding_rule":"floor","vat_issued":null,"version":1,
--    "items":[{"id":"<uuid>","item_name":"차광막","spec":"1.8m×50m","qty":12,"unit_price":45000}]}
create or replace function public.save_invoice(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid := (p ->> 'tenant_id')::uuid;
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_base integer := coalesce((p ->> 'version')::integer, 0);
  v_cur record;
begin
  if v_tenant is null then
    raise exception 'tenant_id 가 없습니다' using errcode = '22023';
  end if;
  if not public.has_role(v_tenant, array['owner', 'admin', 'manager']) then
    raise exception '거래명세서를 저장할 권한이 없습니다' using errcode = '42501';
  end if;

  select id, status, version into v_cur
    from public.invoices where tenant_id = v_tenant and id = v_id;

  if found then
    if v_cur.status = 'confirmed' then
      raise exception '확정된 거래명세서입니다. 확정을 취소한 뒤 수정하세요' using errcode = '40001';
    end if;
    if v_cur.version <> v_base then
      raise exception '다른 기기에서 먼저 수정했습니다(서버 %, 내 %). 새로 고친 뒤 다시 저장하세요', v_cur.version, v_base
        using errcode = '40001';
    end if;
    update public.invoices
       set site_id = (p ->> 'site_id')::uuid,
           partner_id = (p ->> 'partner_id')::uuid,
           doc_type = coalesce(p ->> 'doc_type', doc_type),
           invoice_no = p ->> 'invoice_no',
           invoice_date = coalesce((p ->> 'invoice_date')::date, invoice_date),
           memo = p ->> 'memo',
           rounding_rule = coalesce(p ->> 'rounding_rule', rounding_rule),
           vat_issued = nullif(p ->> 'vat_issued', '')::bigint,
           version = version + 1,
           updated_by = auth.uid()
     where tenant_id = v_tenant and id = v_id;
  else
    insert into public.invoices (id, tenant_id, site_id, partner_id, doc_type, invoice_no, invoice_date, memo,
                                 rounding_rule, vat_issued, status, version, created_by, updated_by)
    values (v_id, v_tenant, (p ->> 'site_id')::uuid, (p ->> 'partner_id')::uuid,
            coalesce(p ->> 'doc_type', '거래명세서'), p ->> 'invoice_no',
            coalesce((p ->> 'invoice_date')::date, current_date), p ->> 'memo',
            coalesce(p ->> 'rounding_rule', 'floor'), nullif(p ->> 'vat_issued', '')::bigint,
            'draft', 1, auth.uid(), auth.uid());
  end if;

  delete from public.invoice_items where tenant_id = v_tenant and invoice_id = v_id;
  insert into public.invoice_items (id, tenant_id, invoice_id, item_name, spec, unit, qty, unit_price, sort_no)
  select coalesce((x ->> 'id')::uuid, gen_random_uuid()),
         v_tenant, v_id,
         coalesce(x ->> 'item_name', ''),
         x ->> 'spec',
         coalesce(x ->> 'unit', 'EA'),
         greatest(coalesce((x ->> 'qty')::numeric, 0), 0),
         greatest(coalesce((x ->> 'unit_price')::bigint, 0), 0),
         (ord - 1)::integer
    from jsonb_array_elements(coalesce(p -> 'items', '[]'::jsonb)) with ordinality as t(x, ord);

  return v_id;
end $$;

-- 8-8) 확정 / 확정 취소
create or replace function public.confirm_daily_report(p_id uuid, p_confirm boolean default true)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_status text;
begin
  select tenant_id, status into v_tenant, v_status from public.daily_reports where id = p_id;
  if v_tenant is null then raise exception '일보를 찾을 수 없습니다' using errcode = '22023'; end if;
  if not public.has_role(v_tenant, array['owner', 'admin', 'manager']) then
    raise exception '권한이 없습니다' using errcode = '42501';
  end if;
  if p_confirm then
    if not exists (select 1 from public.daily_workforce where tenant_id = v_tenant and report_id = p_id) then
      raise exception '공종·인원을 한 줄 이상 넣어야 확정할 수 있습니다' using errcode = '22023';
    end if;
    update public.daily_reports
       set status = 'confirmed', confirmed_at = now(), confirmed_by = auth.uid(), version = version + 1
     where id = p_id and status = 'draft';
  else
    if not public.has_role(v_tenant, array['owner', 'admin']) then
      raise exception '확정 취소는 관리자만 할 수 있습니다' using errcode = '42501';
    end if;
    update public.daily_reports
       set status = 'draft', confirmed_at = null, confirmed_by = null, version = version + 1
     where id = p_id and status = 'confirmed';
  end if;
end $$;

create or replace function public.confirm_invoice(p_id uuid, p_confirm boolean default true, p_force boolean default false)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid;
  v_review boolean;
begin
  select tenant_id, needs_review into v_tenant, v_review from public.invoices where id = p_id;
  if v_tenant is null then raise exception '거래명세서를 찾을 수 없습니다' using errcode = '22023'; end if;
  if not public.has_role(v_tenant, array['owner', 'admin', 'manager']) then
    raise exception '권한이 없습니다' using errcode = '42501';
  end if;
  if p_confirm then
    if v_review and not p_force then
      raise exception '세액 조정액이 ±10원을 넘습니다. 확인 후 p_force=true 로 다시 호출하세요' using errcode = '22023';
    end if;
    update public.invoices
       set status = 'confirmed', confirmed_at = now(), confirmed_by = auth.uid(), version = version + 1
     where id = p_id and status = 'draft';
  else
    if not public.has_role(v_tenant, array['owner', 'admin']) then
      raise exception '확정 취소는 관리자만 할 수 있습니다' using errcode = '42501';
    end if;
    update public.invoices
       set status = 'draft', confirmed_at = null, confirmed_by = null, version = version + 1
     where id = p_id and status = 'confirmed';
  end if;
end $$;

-- ==========================================================================
-- 9. RLS — 명령별 · 역할별 (검토 지적 1·2·3·4)
-- ==========================================================================

do $$
declare t text;
begin
  foreach t in array array['tenants','tenant_members','member_sites','sites','cost_codes',
                           'daily_reports','daily_workforce','partners','invoices','invoice_items','site_docs']
  loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

-- 9-1) tenants
drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated using (public.is_member(id));

drop policy if exists tenants_insert on public.tenants;
create policy tenants_insert on public.tenants
  for insert to authenticated with check (created_by = auth.uid());

drop policy if exists tenants_update on public.tenants;
create policy tenants_update on public.tenants
  for update to authenticated
  using (public.has_role(id, array['owner', 'admin']))
  with check (public.has_role(id, array['owner', 'admin']));

-- 9-2) tenant_members
drop policy if exists tm_select on public.tenant_members;
create policy tm_select on public.tenant_members
  for select to authenticated using (public.is_member(tenant_id));

drop policy if exists tm_insert on public.tenant_members;
create policy tm_insert on public.tenant_members
  for insert to authenticated
  with check (public.has_role(tenant_id, array['owner', 'admin'])
              and user_id is null and status = 'invited');

drop policy if exists tm_update on public.tenant_members;
create policy tm_update on public.tenant_members
  for update to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin']))
  with check (public.has_role(tenant_id, array['owner', 'admin']));

drop policy if exists tm_delete on public.tenant_members;
create policy tm_delete on public.tenant_members
  for delete to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin'])
         and user_id is distinct from auth.uid()
         and role <> 'owner');

-- 9-3) member_sites
drop policy if exists ms_select on public.member_sites;
create policy ms_select on public.member_sites
  for select to authenticated using (public.is_member(tenant_id));

drop policy if exists ms_write on public.member_sites;
create policy ms_write on public.member_sites
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- 9-4) sites
drop policy if exists sites_select on public.sites;
create policy sites_select on public.sites
  for select to authenticated using (public.can_access_site(tenant_id, id));

drop policy if exists sites_write on public.sites;
create policy sites_write on public.sites
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- 9-5) cost_codes
drop policy if exists cost_select on public.cost_codes;
create policy cost_select on public.cost_codes
  for select to authenticated using (public.is_member(tenant_id));

drop policy if exists cost_write on public.cost_codes;
create policy cost_write on public.cost_codes
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- 9-6) daily_reports — 읽기: 멤버+현장권한 / 쓰기: manager 이상
drop policy if exists dr_select on public.daily_reports;
create policy dr_select on public.daily_reports
  for select to authenticated
  using (deleted_at is null and public.can_access_site(tenant_id, site_id));

drop policy if exists dr_insert on public.daily_reports;
create policy dr_insert on public.daily_reports
  for insert to authenticated
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager'])
              and public.can_access_site(tenant_id, site_id));

drop policy if exists dr_update on public.daily_reports;
create policy dr_update on public.daily_reports
  for update to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager'])
         and public.can_access_site(tenant_id, site_id))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager'])
              and public.can_access_site(tenant_id, site_id));

drop policy if exists dr_delete on public.daily_reports;
create policy dr_delete on public.daily_reports
  for delete to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin']));

-- 9-7) daily_workforce — 부모 일보 기준
drop policy if exists dw_select on public.daily_workforce;
create policy dw_select on public.daily_workforce
  for select to authenticated
  using (exists (
    select 1 from public.daily_reports r
     where r.id = daily_workforce.report_id and r.tenant_id = daily_workforce.tenant_id
       and r.deleted_at is null and public.can_access_site(r.tenant_id, r.site_id)
  ));

drop policy if exists dw_write on public.daily_workforce;
create policy dw_write on public.daily_workforce
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager'])
              and exists (
                select 1 from public.daily_reports r
                 where r.id = daily_workforce.report_id and r.tenant_id = daily_workforce.tenant_id
                   and r.status = 'draft'
                   and public.can_access_site(r.tenant_id, r.site_id)
              ));

-- 9-8) partners
drop policy if exists partners_select on public.partners;
create policy partners_select on public.partners
  for select to authenticated using (public.is_member(tenant_id));

drop policy if exists partners_write on public.partners;
create policy partners_write on public.partners
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- 9-9) invoices
drop policy if exists inv_select on public.invoices;
create policy inv_select on public.invoices
  for select to authenticated
  using (deleted_at is null
         and public.is_member(tenant_id)
         and (site_id is null or public.can_access_site(tenant_id, site_id)));

drop policy if exists inv_write on public.invoices;
create policy inv_write on public.invoices
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- 9-10) invoice_items
drop policy if exists ii_select on public.invoice_items;
create policy ii_select on public.invoice_items
  for select to authenticated
  using (exists (
    select 1 from public.invoices i
     where i.id = invoice_items.invoice_id and i.tenant_id = invoice_items.tenant_id
       and i.deleted_at is null and public.is_member(i.tenant_id)
  ));

drop policy if exists ii_write on public.invoice_items;
create policy ii_write on public.invoice_items
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager'])
              and exists (
                select 1 from public.invoices i
                 where i.id = invoice_items.invoice_id and i.tenant_id = invoice_items.tenant_id
                   and i.status = 'draft'
              ));

-- 9-11) site_docs
drop policy if exists docs_select on public.site_docs;
create policy docs_select on public.site_docs
  for select to authenticated
  using (deleted_at is null
         and public.is_member(tenant_id)
         and (site_id is null or public.can_access_site(tenant_id, site_id)));

drop policy if exists docs_write on public.site_docs;
create policy docs_write on public.site_docs
  for all to authenticated
  using (public.has_role(tenant_id, array['owner', 'admin', 'manager']))
  with check (public.has_role(tenant_id, array['owner', 'admin', 'manager']));

-- ==========================================================================
-- 10. 뷰 — 보안 뷰(security_invoker)로 RLS 그대로 적용 (검토 지적 5)
-- ==========================================================================

create or replace view public.v_daily_totals
with (security_invoker = true) as
select r.tenant_id,
       r.site_id,
       date_trunc('month', r.work_date)::date as month,
       count(*)                    as report_days,
       sum(r.total_crew)::int      as crew_sum,
       sum(r.total_md)             as md_sum,
       sum(r.labor_cost)::bigint   as labor_cost
  from public.daily_reports r
 where r.deleted_at is null
 group by 1, 2, 3;

create or replace view public.v_invoice_totals
with (security_invoker = true) as
select i.tenant_id,
       i.site_id,
       date_trunc('month', i.invoice_date)::date as month,
       count(*)                   as invoice_count,
       sum(i.supply_total)::bigint as supply_total,
       sum(i.vat_final)::bigint    as vat_total,
       sum(i.total_amount)::bigint as amount_total,
       count(*) filter (where i.status = 'confirmed') as confirmed_count,
       count(*) filter (where i.needs_review and i.status <> 'confirmed') as review_count
  from public.invoices i
 where i.deleted_at is null
 group by 1, 2, 3;

-- ==========================================================================
-- 11. 권한 — anon 은 아무것도 못 만지고, 로그인 사용자(authenticated)만
-- ==========================================================================
revoke all on public.tenants, public.tenant_members, public.member_sites, public.sites,
              public.cost_codes, public.daily_reports, public.daily_workforce, public.partners,
              public.invoices, public.invoice_items, public.site_docs
  from anon;
revoke all on public.v_daily_totals, public.v_invoice_totals from anon;

grant select, insert, update, delete on public.tenants, public.tenant_members, public.member_sites,
      public.sites, public.cost_codes, public.daily_reports, public.daily_workforce, public.partners,
      public.invoices, public.invoice_items, public.site_docs
  to authenticated;
grant select on public.v_daily_totals, public.v_invoice_totals to authenticated;

revoke all on function
  public.erp_current_email(), public.is_member(uuid), public.has_role(uuid, text[]),
  public.member_scoped(uuid), public.can_access_site(uuid, uuid)
  from public, anon;
grant execute on function
  public.erp_current_email(), public.is_member(uuid), public.has_role(uuid, text[]),
  public.member_scoped(uuid), public.can_access_site(uuid, uuid)
  to authenticated;

grant execute on function
  public.create_tenant(text),
  public.invite_member(uuid, text, text, uuid[], integer),
  public.set_member_role(uuid, text),
  public.accept_invites(),
  public.save_daily_report(jsonb),
  public.save_invoice(jsonb),
  public.confirm_daily_report(uuid, boolean),
  public.confirm_invoice(uuid, boolean, boolean)
  to authenticated;

-- ==========================================================================
-- 12. 확인용 쿼리 (주석 — 필요할 때 하나씩 실행)
-- ==========================================================================
-- 12-1) 내가 속한 테넌트와 역할
--   select t.id, t.name, m.role, m.status from public.tenants t
--     join public.tenant_members m on m.tenant_id = t.id
--    where m.user_id = auth.uid();
-- 12-2) 이번 달 현장별 노무비
--   select s.name, v.report_days, v.crew_sum, v.md_sum, v.labor_cost
--     from public.v_daily_totals v join public.sites s on s.id = v.site_id
--    where v.month = date_trunc('month', current_date)::date;
-- 12-3) 세액이 어긋난(확인필요) 명세서
--   select id, invoice_no, supply_total, vat_calc, vat_issued, vat_adjust
--     from public.invoices where needs_review and status <> 'confirmed';
-- 12-4) 초대 상태 점검
--   select email, role, status, user_id, expires_at from public.tenant_members
--    where tenant_id = '<tenant uuid>' order by created_at;
-- ==========================================================================
