-- HR-Payroll: черновая схема ядра (PostgreSQL 14+)
-- Версия 0.1. Это проектный черновик для обсуждения, не миграция для продакшена.
-- Принципы: аналитика при рождении записи, версионирование правил по датам,
-- проведённые документы не удаляются (только сторно), суммы в numeric(15,2).

create schema if not exists hr;
set search_path = hr;

-- =====================================================================
-- 1. Организационная НСИ
-- =====================================================================

create table legal_entity (
    id              bigserial primary key,
    inn             varchar(12) not null unique,
    kpp             varchar(9),
    name            text not null,
    is_individual   boolean not null default false,   -- ИП
    created_at      timestamptz not null default now()
);

-- Налоговый режим юрлица с периодом действия (ОСНО, УСН 6/15, признак МСП)
create table legal_entity_tax_regime (
    id              bigserial primary key,
    legal_entity_id bigint not null references legal_entity(id),
    regime          varchar(20) not null,   -- OSNO, USN_INCOME, USN_PROFIT, ...
    is_sme          boolean not null default false,
    valid_from      date not null,
    valid_to        date,
    unique (legal_entity_id, valid_from)
);

-- Направление: Перегородки, Серийная мебель, МЗК, Управление фабрикой, Цеховик, СОБ_
create table business_line (
    id              bigserial primary key,
    code            varchar(20) not null unique,
    name            text not null,
    kind            varchar(20) not null check (kind in ('operating','service','non_operating'))
);

-- ЦФО (иерархия)
create table responsibility_center (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    name            text not null,
    parent_id       bigint references responsibility_center(id),
    business_line_id bigint references business_line(id),
    kind            varchar(20) not null check (kind in ('cost','revenue','profit','investment')),
    head_person_id  bigint                              -- FK добавляется ниже
);

-- Центр затрат определяет счёт затрат по умолчанию
create table cost_center (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    name            text not null,
    responsibility_center_id bigint not null references responsibility_center(id),
    cost_type       varchar(20) not null check (cost_type in
                     ('main','auxiliary','overhead_prod','overhead_admin','selling','capex','other')),
    default_account varchar(10) not null              -- 20, 23, 25, 26, 44, 08, 91.02
);

create table org_unit (
    id              bigserial primary key,
    name            text not null,
    parent_id       bigint references org_unit(id),
    legal_entity_id bigint references legal_entity(id),   -- может быть пусто: управленческая структура
    business_line_id bigint not null references business_line(id),
    responsibility_center_id bigint not null references responsibility_center(id),
    default_cost_center_id bigint not null references cost_center(id)
);

create table position (
    id              bigserial primary key,
    name            text not null,
    staff_category  varchar(20) not null check (staff_category in
                     ('worker_main','worker_aux','engineer','admin','sales','management')),
    grade           varchar(10)
);

create table staff_slot (
    id              bigserial primary key,
    org_unit_id     bigint not null references org_unit(id),
    position_id     bigint not null references position(id),
    rate_count      numeric(5,2) not null default 1,
    pay_min         numeric(15,2),
    pay_max         numeric(15,2),
    valid_from      date not null,
    valid_to        date
);

-- =====================================================================
-- 2. Люди, договоры, назначения
-- =====================================================================

create table person (
    id              bigserial primary key,
    last_name       text not null,
    first_name      text not null,
    middle_name     text,
    birth_date      date,
    inn             varchar(12),
    snils           varchar(14),
    restrictions    jsonb not null default '{}'::jsonb,   -- признаки для ст. 99 ТК (беременность, несовершеннолетие и т.п.)
    created_at      timestamptz not null default now()
);

alter table responsibility_center
    add constraint fk_rc_head foreign key (head_person_id) references person(id);

-- Договор: правовая форма отношений с конкретным юрлицом
create table engagement (
    id              bigserial primary key,
    person_id       bigint not null references person(id),
    legal_entity_id bigint not null references legal_entity(id),
    contract_type   varchar(20) not null check (contract_type in
                     ('employment','civil','sole_trader','self_employed')),
    contract_number varchar(50),
    start_date      date not null,
    end_date        date,
    is_main_job     boolean not null default true,
    replaces_engagement_id bigint references engagement(id)  -- перевод ИП → штат по плану легализации
);
create index on engagement(person_id);

create table pay_scheme (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    kind            varchar(30) not null check (kind in
                     ('salary','hourly','piece_individual','piece_team','piece_bonus','salary_plus_percent')),
    params          jsonb not null default '{}'::jsonb
);

create table work_schedule (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    kind            varchar(20) not null check (kind in ('five_day','shift','summarized','flexible','field')),
    accounting_period_months int not null default 1,   -- для суммированного учёта
    template        jsonb not null                     -- шаблон смен: начало, конец, перерывы, цикл
);

-- Назначение: где и на каких условиях работает (версионируется кадровыми документами)
create table assignment (
    id              bigserial primary key,
    engagement_id   bigint not null references engagement(id),
    org_unit_id     bigint not null references org_unit(id),
    position_id     bigint not null references position(id),
    staff_slot_id   bigint references staff_slot(id),
    cost_center_id  bigint not null references cost_center(id),
    pay_scheme_id   bigint not null references pay_scheme(id),
    work_schedule_id bigint not null references work_schedule(id),
    rate_fraction   numeric(4,2) not null default 1,      -- доля ставки
    salary_amount   numeric(15,2),                        -- оклад
    tariff_grade    varchar(10),                          -- разряд
    hourly_rate     numeric(15,2),
    valid_from      date not null,
    valid_to        date,
    source_doc_id   bigint                                -- кадровый документ-основание
);
create index on assignment(engagement_id, valid_from);

-- =====================================================================
-- 3. Календарь, графики, СКУД, табель
-- =====================================================================

create table production_calendar (
    day             date primary key,
    day_type        varchar(15) not null check (day_type in ('work','weekend','holiday','pre_holiday'))
);

create table schedule_plan (                -- план часов на день по назначению
    assignment_id   bigint not null references assignment(id),
    day             date not null,
    planned_hours   numeric(5,2) not null,
    planned_night_hours numeric(5,2) not null default 0,
    shift_start     timestamptz,
    shift_end       timestamptz,
    primary key (assignment_id, day)
);

create table access_point (
    id              bigserial primary key,
    external_id     varchar(64) not null unique,
    name            text not null,
    is_perimeter    boolean not null default true
);

create table access_card (
    id              bigserial primary key,
    person_id       bigint not null references person(id),
    external_id     varchar(64) not null unique,      -- ID карты или биометрического шаблона в СКУД
    valid_from      date not null,
    valid_to        date
);

create table access_event (
    id              bigserial primary key,
    external_event_id varchar(100) not null unique,   -- идемпотентность загрузки
    access_card_id  bigint references access_card(id),
    access_point_id bigint not null references access_point(id),
    direction       varchar(3) not null check (direction in ('in','out')),
    event_time      timestamptz not null,
    loaded_at       timestamptz not null default now()
);
create index on access_event(access_card_id, event_time);

create table work_interval (
    id              bigserial primary key,
    person_id       bigint not null references person(id),
    start_time      timestamptz not null,
    end_time        timestamptz,
    start_event_id  bigint references access_event(id),
    end_event_id    bigint references access_event(id),
    source          varchar(20) not null default 'skud' check (source in ('skud','manual','field_order','waybill'))
);

create table time_code (
    code            varchar(4) primary key,           -- Я, Н, С, РВ, В, ОТ, Б, К, ПР, НН, ...
    name            text not null,
    is_paid         boolean not null
);

create table timesheet_line (
    id              bigserial primary key,
    assignment_id   bigint not null references assignment(id),
    day             date not null,
    time_code       varchar(4) not null references time_code(code),
    hours           numeric(5,2) not null,
    cost_center_id  bigint not null references cost_center(id),
    business_line_id bigint not null references business_line(id),
    prod_order_id   bigint,                           -- заказ, если работа на заказ
    status          varchar(20) not null default 'auto' check (status in
                     ('auto','deviation','confirmed','rejected','locked')),
    memo_id         bigint,                           -- FK ниже
    corrected_period date,                            -- для корректировок прошлых периодов
    created_by      bigint,
    created_at      timestamptz not null default now()
);
create index on timesheet_line(assignment_id, day);

create table deviation (
    id              bigserial primary key,
    timesheet_line_id bigint references timesheet_line(id),
    assignment_id   bigint not null references assignment(id),
    day             date not null,
    kind            varchar(20) not null check (kind in
                     ('late','early_leave','absence','overtime','weekend_work','missing_pair')),
    minutes         int not null,
    employee_comment text,
    decision        varchar(20) check (decision in ('approved','rejected','memo_required')),
    decided_by      bigint references person(id),
    decided_at      timestamptz
);

-- =====================================================================
-- 4. Согласования и служебные записки
-- =====================================================================

create table memo (
    id              bigserial primary key,
    kind            varchar(30) not null check (kind in
                     ('overtime_pre','overtime_post','weekend_work','one_off_bonus',
                      'allowance','bonus_reduction','timesheet_correction')),
    initiator_id    bigint not null references person(id),
    responsibility_center_id bigint not null references responsibility_center(id),
    business_line_id bigint not null references business_line(id),
    prod_order_id   bigint,
    reason          text not null,
    status          varchar(20) not null default 'draft' check (status in
                     ('draft','in_approval','approved','rejected','applied','cancelled')),
    budget_reserved numeric(15,2) not null default 0,
    created_at      timestamptz not null default now()
);

create table memo_line (
    id              bigserial primary key,
    memo_id         bigint not null references memo(id),
    assignment_id   bigint not null references assignment(id),
    day             date,
    hours           numeric(5,2),
    amount          numeric(15,2),
    percent         numeric(7,4),
    employee_consent boolean,                         -- согласие на сверхурочные (ст. 99 ТК РФ)
    compensation    varchar(20) check (compensation in ('pay','time_off'))
);

create table approval_step (
    id              bigserial primary key,
    memo_id         bigint not null references memo(id),
    step_no         int not null,
    role_code       varchar(30) not null,
    approver_id     bigint references person(id),
    decision        varchar(20) check (decision in ('approved','rejected','returned')),
    comment         text,
    decided_at      timestamptz,
    unique (memo_id, step_no)
);

alter table timesheet_line
    add constraint fk_tl_memo foreign key (memo_id) references memo(id);

-- Бюджет ФОТ по ЦФО
create table payroll_budget (
    responsibility_center_id bigint not null references responsibility_center(id),
    period          date not null,                    -- первое число месяца
    item_group      varchar(30) not null,             -- base, overtime, bonus, kpi, ...
    plan_amount     numeric(15,2) not null,
    primary key (responsibility_center_id, period, item_group)
);

-- =====================================================================
-- 5. Сдельная выработка
-- =====================================================================

create table prod_order (                         -- зеркало заказа из ERP
    id              bigserial primary key,
    external_id     varchar(64) not null unique,
    business_line_id bigint not null references business_line(id),
    product_code    varchar(64),
    status          varchar(20) not null
);

alter table timesheet_line add constraint fk_tl_order foreign key (prod_order_id) references prod_order(id);
alter table memo add constraint fk_memo_order foreign key (prod_order_id) references prod_order(id);

create table operation (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    name            text not null,
    cost_center_id  bigint not null references cost_center(id)
);

create table piece_rate (
    id              bigserial primary key,
    operation_id    bigint not null references operation(id),
    product_code    varchar(64),                      -- пусто = для всех изделий операции
    norm_hours      numeric(10,4) not null,           -- норма времени на единицу
    work_grade      varchar(10),
    rate            numeric(15,4) not null,           -- расценка за единицу
    valid_from      date not null,
    valid_to        date
);

create table work_order (                         -- наряд
    id              bigserial primary key,
    external_id     varchar(64) unique,
    kind            varchar(10) not null check (kind in ('individual','team')),
    prod_order_id   bigint references prod_order(id),
    cost_center_id  bigint not null references cost_center(id),
    period_start    date not null,
    period_end      date not null,
    status          varchar(20) not null default 'open' check (status in ('open','closed','locked')),
    closed_by       bigint references person(id)
);

create table work_order_line (
    id              bigserial primary key,
    work_order_id   bigint not null references work_order(id),
    operation_id    bigint not null references operation(id),
    piece_rate_id   bigint not null references piece_rate(id),
    qty_accepted    numeric(15,3) not null,
    qty_defect_worker numeric(15,3) not null default 0,
    qty_defect_other  numeric(15,3) not null default 0,
    amount          numeric(15,2) not null
);

create table work_order_share (                   -- распределение бригадного наряда
    work_order_id   bigint not null references work_order(id),
    assignment_id   bigint not null references assignment(id),
    hours           numeric(7,2) not null,
    ktu             numeric(4,2) not null default 1,
    ktu_reason      text,
    amount          numeric(15,2),                    -- рассчитывается движком
    primary key (work_order_id, assignment_id)
);

-- =====================================================================
-- 6. KPI
-- =====================================================================

create table kpi (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    name            text not null,
    unit            varchar(20) not null,
    higher_is_better boolean not null,
    source          varchar(30) not null              -- erp, planfact, marketplace, manual
);

create table kpi_scale (
    id              bigserial primary key,
    code            varchar(30) not null unique,
    points          jsonb not null                    -- [{"pct":0.8,"k":0.5},{"pct":1.0,"k":1.0},{"pct":1.2,"k":1.5}], ниже первой точки k=0
);

create table kpi_card (
    id              bigserial primary key,
    assignment_id   bigint not null references assignment(id),
    period_start    date not null,
    period_end      date not null,
    target_pct      numeric(7,4) not null,            -- целевая премия, доля от базы
    base_pay_item   varchar(30) not null,             -- база премии: код вида расчёта или группы
    status          varchar(20) not null default 'draft' check (status in ('draft','approved','fact_entered','closed'))
);

create table kpi_card_line (
    id              bigserial primary key,
    kpi_card_id     bigint not null references kpi_card(id),
    kpi_id          bigint not null references kpi(id),
    weight          numeric(5,4) not null,
    plan_value      numeric(18,4) not null,
    fact_value      numeric(18,4),
    scale_id        bigint not null references kpi_scale(id),
    achievement     numeric(9,4),                     -- рассчитывается
    coefficient     numeric(9,4)                      -- рассчитывается
);

-- =====================================================================
-- 7. Расчёт
-- =====================================================================

create table pay_item (                           -- вид расчёта
    code            varchar(30) primary key,
    name            text not null,
    kind            varchar(15) not null check (kind in ('accrual','deduction','tax','employer_tax','info')),
    formula         text not null,                    -- выражение движка правил
    priority        int not null,
    depends_on      varchar(30)[] not null default '{}',
    ndfl_taxable    boolean not null default true,
    contrib_taxable boolean not null default true,
    in_average_pay  boolean not null default true,
    posting_category varchar(30) not null,            -- ключ для правил проводок
    budget_group    varchar(30)
);

create table tax_rate (
    id              bigserial primary key,
    tax_kind        varchar(30) not null,             -- ndfl, contrib_unified, contrib_injury, mrot, npd_limit, ...
    threshold_from  numeric(15,2) not null default 0,
    threshold_to    numeric(15,2),
    rate            numeric(9,6),
    amount          numeric(15,2),                    -- для фиксированных величин (МРОТ, лимиты)
    legal_entity_id bigint references legal_entity(id),  -- пусто = для всех
    valid_from      date not null,
    valid_to        date
);

create table payroll_run (
    id              bigserial primary key,
    legal_entity_id bigint not null references legal_entity(id),
    period          date not null,                    -- период регистрации (первое число месяца)
    kind            varchar(15) not null check (kind in ('advance','final','interim','recalc')),
    status          varchar(20) not null default 'draft' check (status in ('draft','calculated','approved','posted','locked')),
    approved_by     bigint references person(id),
    approved_at     timestamptz
);

create table payroll_line (
    id              bigserial primary key,
    payroll_run_id  bigint not null references payroll_run(id),
    engagement_id   bigint not null references engagement(id),
    assignment_id   bigint references assignment(id),
    pay_item_code   varchar(30) not null references pay_item(code),
    accrual_period  date not null,                    -- за какой период (для перерасчётов)
    amount          numeric(15,2) not null,
    base_amount     numeric(15,2),
    hours           numeric(7,2),
    -- обязательные аналитики
    business_line_id bigint not null references business_line(id),
    responsibility_center_id bigint not null references responsibility_center(id),
    cost_center_id  bigint not null references cost_center(id),
    prod_order_id   bigint references prod_order(id),
    -- прослеживаемость
    calc_trace      jsonb not null,                   -- формула и значения переменных
    source_refs     jsonb not null default '[]'::jsonb, -- ссылки на строки табеля, наряды, записки, карты KPI
    reverses_line_id bigint references payroll_line(id) -- сторно
);
create index on payroll_line(engagement_id, accrual_period);

-- =====================================================================
-- 8. Взаиморасчёты и выплаты
-- =====================================================================

create table payment_batch (                      -- ведомость / реестр в банк
    id              bigserial primary key,
    legal_entity_id bigint not null references legal_entity(id),
    payroll_run_id  bigint not null references payroll_run(id),
    pay_date        date not null,
    method          varchar(10) not null check (method in ('bank','cash')),
    status          varchar(20) not null default 'draft' check (status in ('draft','approved','sent','paid','partially_paid')),
    planfact_ref    varchar(64)                       -- ссылка на платёж в ПланФакт
);

create table payment_line (
    id              bigserial primary key,
    payment_batch_id bigint not null references payment_batch(id),
    engagement_id   bigint not null references engagement(id),
    amount          numeric(15,2) not null,
    status          varchar(15) not null default 'planned' check (status in ('planned','paid','returned','deposited'))
);

-- =====================================================================
-- 9. Двойная запись
-- =====================================================================

create table posting_rule (
    id              bigserial primary key,
    priority        int not null,                     -- меньше = важнее
    source_kind     varchar(20) not null check (source_kind in ('payroll_line','payment_line','reserve','allocation')),
    posting_category varchar(30),                     -- из pay_item; пусто = любой
    contract_type   varchar(20),
    cost_type       varchar(20),
    legal_entity_id bigint references legal_entity(id),
    intercompany    boolean,                          -- направление строки ≠ направление плательщика
    debit_account   varchar(10) not null,             -- '{cost}' = счёт центра затрат
    credit_account  varchar(10) not null,
    ledger          varchar(15) not null check (ledger in ('management','statutory','both')),
    valid_from      date not null,
    valid_to        date
);

create table gl_entry (
    id              bigserial primary key,
    ledger          varchar(15) not null check (ledger in ('management','statutory')),
    legal_entity_id bigint not null references legal_entity(id),
    entry_date      date not null,
    period          date not null,
    debit_account   varchar(10) not null,
    credit_account  varchar(10) not null,
    amount          numeric(15,2) not null check (amount <> 0),
    -- аналитики Дт / Кт
    dt_business_line_id bigint references business_line(id),
    dt_cost_center_id   bigint references cost_center(id),
    dt_prod_order_id    bigint references prod_order(id),
    kt_business_line_id bigint references business_line(id),
    person_id       bigint references person(id),
    -- происхождение
    posting_rule_id bigint not null references posting_rule(id),
    payroll_line_id bigint references payroll_line(id),
    payment_line_id bigint references payment_line(id),
    created_at      timestamptz not null default now()
);
create index on gl_entry(ledger, legal_entity_id, period);

-- Закрытые периоды: изменения запрещены, только сторно в открытом периоде
create table period_lock (
    legal_entity_id bigint not null references legal_entity(id),
    period          date not null,
    area            varchar(20) not null check (area in ('timesheet','payroll','gl')),
    locked_by       bigint references person(id),
    locked_at       timestamptz not null default now(),
    primary key (legal_entity_id, period, area)
);

-- Аудит изменений (заполняется триггерами)
create table audit_log (
    id              bigserial primary key,
    table_name      text not null,
    row_id          bigint not null,
    action          varchar(10) not null,
    old_data        jsonb,
    new_data        jsonb,
    changed_by      bigint,
    changed_at      timestamptz not null default now()
);

-- =====================================================================
-- 10. Пример контроля: сальдо по счёту 70 на сотрудника
-- =====================================================================

create view v_account70_balance as
select legal_entity_id,
       person_id,
       period,
       sum(case when credit_account = '70' then amount else 0 end)
     - sum(case when debit_account  = '70' then amount else 0 end) as credit_balance
from gl_entry
where ledger = 'management'
group by legal_entity_id, person_id, period;
