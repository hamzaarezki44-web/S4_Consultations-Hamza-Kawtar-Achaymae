/* =====================================================================
   M357 · Projet · Sujet S4 — Consultations externes de la Clinique Ennour
   Script 02 : alimentation de l'entrepôt ConsultDW (schéma dbo)
   ---------------------------------------------------------------------
   Prérequis : script 01_ConsultDW_donnees.sql exécuté (staging area stg).
   Exécution : tout le script d'un seul tenant (F5), ou bloc par bloc.
   Le script peut être relancé : chaque bloc vide ses tables avant de les
   remplir. Il reste juste si la staging area change (nouvelles lignes,
   doublons, codes inconnus, mise à jour d'un référentiel).

   PROCESSUS : la prise de rendez-vous en consultation externe.
   GRAIN     : une ligne de FAIT_RDV = un rendez-vous (un num_rdv),
               daté par la date du rendez-vous (date_rdv).
   DIMENSIONS: DIM_DATE (date du rendez-vous), DIM_MEDECIN (la spécialité
               est recopiée comme attribut : pas de flocon), DIM_CANAL.
   MESURES   : tarif_mad (recettes), delai_obtention_j (calculé),
               est_absent / est_annule / est_honore (indicateurs 0/1).
   ===================================================================== */
USE ConsultDW;
GO

/* ---------- Bloc 0 · Profilage : regarder les données avant de modéliser ---------- */
-- Résultats -> partie A de la fiche de preuves.
-- 0a. Chaque identifiant est-il unique ? (lignes, identifiants distincts, lignes en trop)
SELECT COUNT(*)                           AS nb_lignes,
       COUNT(DISTINCT num_rdv)            AS nb_identifiants,
       COUNT(*) - COUNT(DISTINCT num_rdv) AS nb_lignes_en_trop
FROM   stg.RDV;

-- 0a bis. Les doublons sont-ils des copies exactes ? (0 = oui : SELECT DISTINCT * suffit)
SELECT COUNT(*) AS nb_id_avec_contenus_differents
FROM  (SELECT num_rdv FROM (SELECT DISTINCT * FROM stg.RDV) d
       GROUP BY num_rdv HAVING COUNT(*) > 1) x;

-- 0b. Codes de l'extrait absents de leur référentiel (une requête par colonne de code)
-- 0b-1. code_medecin
SELECT s.code_medecin, COUNT(*) AS nb_lignes
FROM   stg.RDV s
LEFT JOIN stg.MEDECIN r ON r.code_medecin = s.code_medecin
WHERE  r.code_medecin IS NULL
GROUP BY s.code_medecin;

-- 0b-2. code_canal
SELECT s.code_canal, COUNT(*) AS nb_lignes
FROM   stg.RDV s
LEFT JOIN stg.CANAL r ON r.code_canal = s.code_canal
WHERE  r.code_canal IS NULL
GROUP BY s.code_canal;

-- 0b-3. code_specialite des médecins absent du référentiel des spécialités
SELECT m.code_specialite, COUNT(*) AS nb_medecins
FROM   stg.MEDECIN m
LEFT JOIN stg.SPECIALITE r ON r.code_specialite = m.code_specialite
WHERE  r.code_specialite IS NULL
GROUP BY m.code_specialite;

-- 0c. Étendue des mesures (une ligne par mesure)
SELECT N'tarif_mad' AS mesure, MIN(tarif_mad) AS minimum, MAX(tarif_mad) AS maximum,
       AVG(tarif_mad) AS moyenne
FROM   stg.RDV
UNION ALL
SELECT N'delai_obtention_j (calculé)',
       MIN(DATEDIFF(DAY, date_prise_rdv, date_rdv)),
       MAX(DATEDIFF(DAY, date_prise_rdv, date_rdv)),
       AVG(CAST(DATEDIFF(DAY, date_prise_rdv, date_rdv) AS DECIMAL(10,2)))
FROM   stg.RDV;

-- 0d. Valeurs du statut (sert à calculer est_absent)
SELECT statut, COUNT(*) AS nb_lignes, MIN(tarif_mad) AS tarif_min, MAX(tarif_mad) AS tarif_max
FROM   stg.RDV
GROUP BY statut;

-- 0e. Dates : la date du rendez-vous doit exister dans DIM_DATE (2024-2025) ;
--     la date de prise peut être antérieure (fin 2023) : elle n'est pas une clé.
SELECT MIN(date_rdv) AS premier_rdv, MAX(date_rdv) AS dernier_rdv,
       MIN(date_prise_rdv) AS premiere_prise, MAX(date_prise_rdv) AS derniere_prise,
       SUM(CASE WHEN date_rdv NOT BETWEEN '2024-01-01' AND '2025-12-31' THEN 1 ELSE 0 END) AS nb_rdv_hors_periode,
       SUM(CASE WHEN date_prise_rdv > date_rdv THEN 1 ELSE 0 END) AS nb_delais_negatifs
FROM   stg.RDV;
GO

/* ---------- Bloc 1 · Créer le modèle en étoile (schéma dbo) ---------- */
-- On supprime d'abord la table de faits : elle référence les dimensions.
DROP TABLE IF EXISTS dbo.FAIT_RDV;
DROP TABLE IF EXISTS dbo.DIM_MEDECIN;
DROP TABLE IF EXISTS dbo.DIM_CANAL;
DROP TABLE IF EXISTS dbo.DIM_DATE;

-- 1a. DIM_DATE : FOURNIE, ne rien changer
CREATE TABLE dbo.DIM_DATE (
    cle_date          INT          NOT NULL CONSTRAINT PK_DIM_DATE PRIMARY KEY,  -- 20250314
    date_complete     DATE         NOT NULL,
    jour              INT          NOT NULL,
    mois              INT          NOT NULL,
    libelle_mois      NVARCHAR(20) NOT NULL,
    trimestre         INT          NOT NULL,
    annee             INT          NOT NULL,
    num_jour_semaine  INT          NOT NULL,   -- 1 = lundi … 7 = dimanche
    jour_semaine      NVARCHAR(20) NOT NULL,
    est_week_end      BIT          NOT NULL
);

-- 1b. DIM_MEDECIN : référentiel stg.MEDECIN ; la spécialité (stg.SPECIALITE)
--     est recopiée comme attribut (étoile sans flocon).
CREATE TABLE dbo.DIM_MEDECIN (
    cle_medecin      INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DIM_MEDECIN PRIMARY KEY, -- clé de substitution
    code_medecin     VARCHAR(6)   NOT NULL CONSTRAINT UQ_DIM_MEDECIN_code UNIQUE,       -- clé naturelle
    nom              NVARCHAR(40) NOT NULL,
    code_specialite  VARCHAR(6)   NOT NULL,
    specialite       NVARCHAR(40) NOT NULL,
    statut           NVARCHAR(20) NOT NULL
);

-- 1c. DIM_CANAL : référentiel stg.CANAL
CREATE TABLE dbo.DIM_CANAL (
    cle_canal   INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DIM_CANAL PRIMARY KEY,
    code_canal  VARCHAR(6)   NOT NULL CONSTRAINT UQ_DIM_CANAL_code UNIQUE,
    libelle     NVARCHAR(40) NOT NULL
);

-- 1d. La table de faits.
-- Grain : une ligne = un rendez-vous (num_rdv), daté par date_rdv.
CREATE TABLE dbo.FAIT_RDV (
    num_rdv            VARCHAR(12)  NOT NULL CONSTRAINT PK_FAIT_RDV PRIMARY KEY,  -- protège le grain
    cle_date           INT          NOT NULL CONSTRAINT FK_FAIT_RDV_DATE    REFERENCES dbo.DIM_DATE (cle_date),
    cle_medecin        INT          NOT NULL CONSTRAINT FK_FAIT_RDV_MEDECIN REFERENCES dbo.DIM_MEDECIN (cle_medecin),
    cle_canal          INT          NOT NULL CONSTRAINT FK_FAIT_RDV_CANAL   REFERENCES dbo.DIM_CANAL (cle_canal),
    date_prise_rdv     DATE         NOT NULL,      -- gardée pour info (peut être en 2023 : pas une clé)
    statut             NVARCHAR(10) NOT NULL,      -- Honoré / Absent / Annulé (dimension dégénérée)
    tarif_mad          DECIMAL(8,2) NOT NULL,      -- mesure principale : recettes
    delai_obtention_j  INT          NOT NULL,      -- calculé : jours entre prise et rendez-vous
    est_absent         INT          NOT NULL,      -- 1 si statut « Absent », 0 sinon
    est_annule         INT          NOT NULL,      -- 1 si statut « Annulé », 0 sinon
    est_honore         INT          NOT NULL       -- 1 si statut « Honoré », 0 sinon
);
GO

/* ---------- Bloc 2 · DIM_DATE, générée : FOURNI, ne rien changer ---------- */
-- Une ligne par jour du 2024-01-01 au 2025-12-31 : 731 lignes.
DELETE FROM dbo.FAIT_RDV;
DELETE FROM dbo.DIM_DATE;
SET LANGUAGE French;   -- noms des jours et des mois en français
WITH nombres AS (
    SELECT TOP (731) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
    FROM   sys.all_objects a CROSS JOIN sys.all_objects b
),
jours AS (
    SELECT DATEADD(DAY, i, CAST('2024-01-01' AS DATE)) AS d FROM nombres
)
INSERT INTO dbo.DIM_DATE (cle_date, date_complete, jour, mois, libelle_mois, trimestre,
                          annee, num_jour_semaine, jour_semaine, est_week_end)
SELECT CONVERT(INT, CONVERT(CHAR(8), d, 112)),           -- 2025-03-14 -> 20250314
       d, DAY(d), MONTH(d), DATENAME(MONTH, d), DATEPART(QUARTER, d), YEAR(d),
       DATEDIFF(DAY, '19000101', d) % 7 + 1,              -- le 1900-01-01 était un lundi
       DATENAME(WEEKDAY, d),
       CASE WHEN DATEDIFF(DAY, '19000101', d) % 7 >= 5 THEN 1 ELSE 0 END
FROM   jours;
GO

/* ---------- Bloc 3a · DIM_MEDECIN, avec son membre « Inconnu » ---------- */
-- Le membre -1 reçoit les rendez-vous dont le médecin est absent du référentiel.
DELETE FROM dbo.FAIT_RDV;
DELETE FROM dbo.DIM_MEDECIN;
SET IDENTITY_INSERT dbo.DIM_MEDECIN ON;
INSERT INTO dbo.DIM_MEDECIN (cle_medecin, code_medecin, nom, code_specialite, specialite, statut)
VALUES (-1, '?', N'Inconnu', '?', N'Inconnu', N'Inconnu');
SET IDENTITY_INSERT dbo.DIM_MEDECIN OFF;
WITH medecin AS (   -- une seule ligne par code, même si le référentiel en reçoit deux
    SELECT m.*, ROW_NUMBER() OVER (PARTITION BY m.code_medecin ORDER BY m.nom) AS rn
    FROM   stg.MEDECIN m
)
INSERT INTO dbo.DIM_MEDECIN (code_medecin, nom, code_specialite, specialite, statut)
SELECT m.code_medecin, m.nom, m.code_specialite,
       COALESCE(sp.libelle, N'Inconnu'),            -- spécialité absente du référentiel -> Inconnu
       m.statut
FROM   medecin m
OUTER APPLY (SELECT TOP (1) s.libelle FROM stg.SPECIALITE s
             WHERE s.code_specialite = m.code_specialite ORDER BY s.libelle) sp
WHERE  m.rn = 1;
GO

/* ---------- Bloc 3b · DIM_CANAL, avec son membre « Inconnu » ---------- */
DELETE FROM dbo.FAIT_RDV;
DELETE FROM dbo.DIM_CANAL;
SET IDENTITY_INSERT dbo.DIM_CANAL ON;
INSERT INTO dbo.DIM_CANAL (cle_canal, code_canal, libelle)
VALUES (-1, '?', N'Inconnu');
SET IDENTITY_INSERT dbo.DIM_CANAL OFF;
WITH canal AS (
    SELECT c.*, ROW_NUMBER() OVER (PARTITION BY c.code_canal ORDER BY c.libelle) AS rn
    FROM   stg.CANAL c
)
INSERT INTO dbo.DIM_CANAL (code_canal, libelle)
SELECT code_canal, libelle
FROM   canal
WHERE  rn = 1;
GO

/* ---------- Bloc 4 · La table de faits FAIT_RDV ---------- */
-- Règle doublons : une seule ligne par num_rdv. Pour une copie exacte, c'est
-- le même résultat que SELECT DISTINCT * ; si un même num_rdv arrivait avec
-- deux contenus différents, on garde la prise de rendez-vous la plus récente
-- (au lieu d'une erreur de clé primaire).
-- Règle codes inconnus : LEFT JOIN + COALESCE(…, -1) -> membre « Inconnu ».
DELETE FROM dbo.FAIT_RDV;
WITH source AS (
    SELECT r.*,
           ROW_NUMBER() OVER (PARTITION BY r.num_rdv
                              ORDER BY r.date_prise_rdv DESC, r.date_rdv DESC,
                                       r.code_medecin, r.code_canal, r.statut, r.tarif_mad) AS rn
    FROM   stg.RDV r
)
INSERT INTO dbo.FAIT_RDV (num_rdv, cle_date, cle_medecin, cle_canal, date_prise_rdv, statut,
                          tarif_mad, delai_obtention_j, est_absent, est_annule, est_honore)
SELECT s.num_rdv,
       CONVERT(INT, CONVERT(CHAR(8), s.date_rdv, 112)),          -- le grain retient la date du RDV
       COALESCE(dm.cle_medecin, -1),                             -- médecin inconnu -> -1
       COALESCE(dc.cle_canal, -1),                               -- canal inconnu   -> -1
       s.date_prise_rdv,
       s.statut,
       s.tarif_mad,
       DATEDIFF(DAY, s.date_prise_rdv, s.date_rdv),              -- delai_obtention_j
       CASE WHEN s.statut = N'Absent' THEN 1 ELSE 0 END,         -- est_absent
       CASE WHEN s.statut = N'Annulé' THEN 1 ELSE 0 END,         -- est_annule
       CASE WHEN s.statut = N'Honoré' THEN 1 ELSE 0 END          -- est_honore
FROM   source s
LEFT JOIN dbo.DIM_MEDECIN dm ON dm.code_medecin = s.code_medecin  -- LEFT JOIN : aucun fait perdu
LEFT JOIN dbo.DIM_CANAL   dc ON dc.code_canal   = s.code_canal
WHERE  s.rn = 1;
GO

/* ---------- Bloc 5 · Contrôles : partie B de la fiche de preuves ---------- */
-- 5a. Identifiants présents plusieurs fois dans l'extrait
SELECT num_rdv, COUNT(*) AS nb
FROM   stg.RDV
GROUP BY num_rdv
HAVING COUNT(*) > 1
ORDER BY num_rdv;

SELECT COUNT(*) AS nb_identifiants_en_double,
       SUM(nb - 1) AS nb_lignes_en_trop
FROM  (SELECT num_rdv, COUNT(*) AS nb FROM stg.RDV GROUP BY num_rdv HAVING COUNT(*) > 1) d;

-- 5b. Faits rattachés au membre « Inconnu » (une ligne par dimension)
SELECT N'DIM_MEDECIN' AS dimension, COUNT(*) AS nb_inconnus FROM dbo.FAIT_RDV WHERE cle_medecin = -1
UNION ALL
SELECT N'DIM_CANAL',                COUNT(*)                FROM dbo.FAIT_RDV WHERE cle_canal   = -1;

-- 5b bis. Détail des codes envoyés vers « Inconnu »
SELECT N'code_canal' AS colonne, r.code_canal AS code, COUNT(DISTINCT r.num_rdv) AS nb_rdv
FROM   stg.RDV r LEFT JOIN dbo.DIM_CANAL d ON d.code_canal = r.code_canal
WHERE  d.cle_canal IS NULL GROUP BY r.code_canal
UNION ALL
SELECT N'code_medecin', r.code_medecin, COUNT(DISTINCT r.num_rdv)
FROM   stg.RDV r LEFT JOIN dbo.DIM_MEDECIN d ON d.code_medecin = r.code_medecin
WHERE  d.cle_medecin IS NULL GROUP BY r.code_medecin;

-- 5c. Total de contrôle : les deux lignes doivent être identiques.
--     Staging : chaque num_rdv compté une fois, avec la même règle qu'au bloc 4
--     (pour des doublons exacts, identique à SELECT DISTINCT * FROM stg.RDV).
WITH source AS (
    SELECT r.*,
           ROW_NUMBER() OVER (PARTITION BY r.num_rdv
                              ORDER BY r.date_prise_rdv DESC, r.date_rdv DESC,
                                       r.code_medecin, r.code_canal, r.statut, r.tarif_mad) AS rn
    FROM   stg.RDV r
)
SELECT N'Staging (sans doublon)' AS source, COUNT(*) AS nb_lignes,
       SUM(s.tarif_mad) AS total_tarif_mad,
       SUM(DATEDIFF(DAY, s.date_prise_rdv, s.date_rdv)) AS total_delai_j,
       SUM(CASE WHEN s.statut = N'Absent' THEN 1 ELSE 0 END) AS nb_absents
FROM   source s
WHERE  s.rn = 1
UNION ALL
SELECT N'Entrepôt', COUNT(*), SUM(tarif_mad), SUM(delai_obtention_j), SUM(est_absent)
FROM   dbo.FAIT_RDV;

-- 5d. Nombre de lignes de chaque table de l'entrepôt (membre « Inconnu » compris)
SELECT N'dbo.DIM_DATE' AS table_entrepot, COUNT(*) AS nb_lignes FROM dbo.DIM_DATE
UNION ALL SELECT N'dbo.DIM_MEDECIN', COUNT(*) FROM dbo.DIM_MEDECIN
UNION ALL SELECT N'dbo.DIM_CANAL',   COUNT(*) FROM dbo.DIM_CANAL
UNION ALL SELECT N'dbo.FAIT_RDV',    COUNT(*) FROM dbo.FAIT_RDV;
GO
