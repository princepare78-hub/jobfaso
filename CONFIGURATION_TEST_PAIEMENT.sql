-- JOBFASO — mode TEST des frais de candidature
-- À exécuter une seule fois dans Supabase > SQL Editor.
-- Ce script ne débite aucun compte Orange Money ou Moov Money.

-- 1) Salaire mensuel numérique obligatoire pour les nouvelles annonces.
alter table public.jobs add column if not exists salary_monthly integer;

-- Récupération automatique des anciens salaires lorsqu'ils contiennent un montant lisible.
update public.jobs
set salary_monthly = nullif(regexp_replace(coalesce(salary, ''), '[^0-9]', '', 'g'), '')::integer
where salary_monthly is null
  and nullif(regexp_replace(coalesce(salary, ''), '[^0-9]', '', 'g'), '') is not null;

-- 2) Historique des paiements de test.
create table if not exists public.candidate_payments (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references public.jobs(id) on delete cascade,
  candidate_id uuid not null references auth.users(id) on delete cascade,
  amount integer not null check (amount > 0),
  method text not null check (method in ('orange_money', 'moov_money')),
  status text not null default 'paid' check (status in ('paid', 'failed')),
  mode text not null default 'test' check (mode in ('test', 'live')),
  created_at timestamptz not null default now()
);

alter table public.applications add column if not exists payment_id uuid references public.candidate_payments(id);
alter table public.applications add column if not exists application_fee integer;
alter table public.applications add column if not exists payment_method text;
alter table public.applications add column if not exists payment_mode text default 'test';

alter table public.candidate_payments enable row level security;
-- Aucune politique publique : les paiements ne sont consultables que par les fonctions sécurisées / rôles autorisés.

-- 3) Fonction atomique : enregistre le paiement TEST, la candidature et ferme l'annonce.
-- Le verrou FOR UPDATE empêche deux candidats de prendre simultanément la même annonce.
create or replace function public.jobfaso_test_pay_and_apply(
  p_job_id uuid,
  p_cand_name text,
  p_cand_phone text,
  p_cand_email text default null,
  p_cv_link text default null,
  p_message text default null,
  p_cv_data jsonb default null,
  p_method text default 'orange_money'
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_candidate uuid := auth.uid();
  v_job public.jobs%rowtype;
  v_salary integer;
  v_fee integer;
  v_payment uuid;
begin
  if v_candidate is null then
    return jsonb_build_object('ok', false, 'message', 'Connectez-vous avec un compte candidat.');
  end if;

  if not exists (select 1 from public.profiles where id = v_candidate and role = 'candidate') then
    return jsonb_build_object('ok', false, 'message', 'Cette action est réservée aux comptes candidats.');
  end if;

  if p_method not in ('orange_money', 'moov_money') then
    return jsonb_build_object('ok', false, 'message', 'Moyen de paiement invalide.');
  end if;

  if coalesce(trim(p_cand_name), '') = '' or coalesce(trim(p_cand_phone), '') = '' then
    return jsonb_build_object('ok', false, 'message', 'Veuillez renseigner votre nom et votre téléphone.');
  end if;

  select * into v_job
  from public.jobs
  where id = p_job_id
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'message', 'Cette annonce n’existe plus.');
  end if;

  if v_job.open is not true or v_job.approval <> 'approved'
     or (v_job.deadline is not null and v_job.deadline < current_date) then
    return jsonb_build_object('ok', false, 'message', 'Cette annonce n’est plus disponible.');
  end if;

  if exists (select 1 from public.applications a where a.job_id = p_job_id) then
    update public.jobs set open = false where id = p_job_id;
    return jsonb_build_object('ok', false, 'message', 'Cette annonce vient d’être prise par un autre candidat.');
  end if;

  v_salary := coalesce(v_job.salary_monthly,
    nullif(regexp_replace(coalesce(v_job.salary, ''), '[^0-9]', '', 'g'), '')::integer);
  if v_salary is null or v_salary <= 0 then
    return jsonb_build_object('ok', false, 'message', 'Le recruteur doit renseigner le salaire mensuel de cette annonce.');
  end if;

  if v_salary < 100000 then v_fee := 1000;
  elsif v_salary < 150000 then v_fee := 2000;
  elsif v_salary < 200000 then v_fee := 3000;
  else v_fee := 5000;
  end if;

  insert into public.candidate_payments(job_id, candidate_id, amount, method, status, mode)
  values (p_job_id, v_candidate, v_fee, p_method, 'paid', 'test')
  returning id into v_payment;

  insert into public.applications(
    job_id, candidate_id, cand_name, cand_phone, cand_email, cv_link, message, cv_data,
    payment_id, application_fee, payment_method, payment_mode
  ) values (
    p_job_id, v_candidate, trim(p_cand_name), trim(p_cand_phone), p_cand_email, p_cv_link, p_message, p_cv_data,
    v_payment, v_fee, p_method, 'test'
  );

  update public.jobs set open = false where id = p_job_id;

  return jsonb_build_object('ok', true, 'payment_id', v_payment, 'amount', v_fee, 'mode', 'test');
exception
  when unique_violation then
    return jsonb_build_object('ok', false, 'message', 'Vous avez déjà postulé ou cette annonce vient d’être prise.');
end;
$$;

revoke all on function public.jobfaso_test_pay_and_apply(uuid, text, text, text, text, text, jsonb, text) from public;
grant execute on function public.jobfaso_test_pay_and_apply(uuid, text, text, text, text, text, jsonb, text) to authenticated;

-- 4) Vérification rapide des colonnes ajoutées.
select column_name, data_type
from information_schema.columns
where table_schema = 'public'
  and table_name in ('jobs', 'applications', 'candidate_payments')
  and column_name in ('salary_monthly', 'payment_id', 'application_fee', 'payment_method', 'payment_mode')
order by table_name, column_name;
