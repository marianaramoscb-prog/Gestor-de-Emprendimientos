-- Plano interactivo de lotes (28/11/2026). Migración "plano_de_lotes" en Supabase.
-- proyectos.plano = {"img": "../planos/<id>.jpg", "datos": "../planos/<id>.json"}
-- El JSON (en docs/planos/) tiene {"w","h","lotes":{"<codigo>":[[x,y],...]}}: el contorno de cada
-- unidad sobre la imagen, emparejado por unidades.codigo. Se generan desde el PDF del plano con los
-- scripts de CB/planos/<barrio>/.
alter table public.proyectos add column if not exists plano jsonb;
