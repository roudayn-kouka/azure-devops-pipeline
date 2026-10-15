# Azure DevOps Pipeline — Dynamics 365 CRM On-Premises

![Azure DevOps Server](https://img.shields.io/badge/Azure%20DevOps-Server%20on--prem-0078D4?logo=azuredevops&logoColor=white)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)
![Dynamics 365](https://img.shields.io/badge/Dynamics%20365-CRM%20on--premises-7C3AED)
![CI/CD](https://img.shields.io/badge/CI%2FCD-YAML%20pipeline-2EA043)

Pipeline **Azure DevOps** (YAML) qui automatise le déploiement de **solutions Dynamics 365 CRM on-premises** d'une organisation source vers une organisation cible. Il s'exécute sur un **agent auto-hébergé** placé dans le même domaine Active Directory que les serveurs CRM.

Le pipeline exporte la solution depuis la source, sauvegarde la version installée dans la cible, importe la nouvelle version, vérifie que les composants critiques sont actifs et, si besoin, effectue un **rollback intelligent par composant**. Seuls les composants en échec reviennent à leur version précédente, le reste de la solution conserve la nouvelle version.

> Version **on-premises** : authentification AD / IFD avec un compte de service, sans App Registration Azure AD, sans Service Connection Power Platform et sans `pac` CLI. Toute la communication avec le CRM passe par le module `Microsoft.Xrm.Data.PowerShell`.

---

## Sommaire

- [Architecture](#architecture)
- [Fonctionnalités](#fonctionnalités)
- [Structure du projet](#structure-du-projet)
- [Étapes du pipeline](#étapes-du-pipeline)
- [Rollback intelligent par composant](#rollback-intelligent-par-composant)
- [Prérequis](#prérequis)
- [Configuration](#configuration)
- [Utilisation](#utilisation)
- [Exécution locale des scripts](#exécution-locale-des-scripts)
- [Limites connues et pistes d'amélioration](#limites-connues-et-pistes-damélioration)
- [Auteur](#auteur)

---

## Architecture

![Architecture](docs/architecture.png)

---

## Fonctionnalités

- **Déclenchement par tag Git** (`ReadyToDeploy`, `Hotfix`, `Release`). Le déclenchement sur push de branche est désactivé, et le bouton « Run pipeline » reste disponible pour un lancement manuel.
- **Paramètres saisis au lancement** : nom de la solution, environnement source et cible, type d'export (Managed ou Unmanaged), options du rollback.
- **Environnements centralisés** dans `environments.json` : ajouter une organisation ne demande aucune modification des scripts.
- **Contrôle de connexion avant déploiement** sur la source et sur la cible : le job échoue tôt si l'URL, les identifiants ou le mode d'authentification sont incorrects.
- **Vérification de l'existence de la solution** dans la source avant l'export (`uniquename` exact).
- **Sauvegarde automatique** de la solution déjà installée dans la cible avant de l'écraser.
- **Validation après déploiement** : workflows activés, steps de plugins activés.
- **Rollback intelligent** sur les composants `Workflow` et `PluginAssembly`.
- **Traçabilité** : le zip exporté, la sauvegarde et le zip corrigé sont publiés en artefact de build, même en cas d'échec. Les runs déclenchés par tag reçoivent le build tag `triggered-by-<tag>`.
- **Mode batch** (hors pipeline) : déploiement de plusieurs solutions dans l'ordre défini par un `manifest.json`.

---

## Structure du projet

```text
azure-devops-pipeline/
├── azure-pipelines-solutions-onprem.yml   # Définition du pipeline (triggers, paramètres, étapes)
├── environments.json                      # Clé d'environnement → URL du serveur + organisation
├── Connect-OnPrem.ps1                     # Test de connexion AD / IFD (contrôle fail-fast)
├── Export-Import-Solutions-OnPrem.ps1     # Export → sauvegarde → import → validation → rollback
├── Test-DeployedSolution.ps1              # Validation après déploiement (workflows, plugin steps)
├── Invoke-SmartComponentRollback.ps1      # Construction du zip corrigé (rollback par composant)
└── docs/
    └── architecture.png                   # Schéma d'architecture
```

| Script | Rôle | Sortie |
|---|---|---|
| `Connect-OnPrem.ps1` | Ouvre une connexion `Get-CrmConnection` et vérifie `IsReady` | code de sortie 0 / 1 |
| `Export-Import-Solutions-OnPrem.ps1` | Orchestre tout le déploiement d'une ou plusieurs solutions | zips dans `BuildDirectory` |
| `Test-DeployedSolution.ps1` | Interroge l'organisation cible sur l'état des composants listés | `{ IsHealthy, FailedComponents }` |
| `Invoke-SmartComponentRollback.ps1` | Fusionne la sauvegarde et la nouvelle version dans `customizations.xml` | `{ CorrectedZipPath, RolledBack, Skipped }` |

---

## Étapes du pipeline

| # | Étape | Détail |
|---|---|---|
| 0 | Récupération du repo | `checkout: self` |
| 0bis | Vérification des paramètres | nom de solution obligatoire, source ≠ cible |
| 0ter | Détection du déclencheur | tag → variable `deployTrigger` + build tag `triggered-by-<tag>`, sinon `Manual` |
| 1 | Module de connexion | installe `Microsoft.Xrm.Data.PowerShell` s'il est absent |
| 2 | Résolution des URLs | lit `environments.json` et définit `sourceServerUrl` / `targetServerUrl` |
| 3 | Connexion source | `Connect-OnPrem.ps1` sur la source |
| 4 | Connexion cible | `Connect-OnPrem.ps1` sur la cible |
| 5 | Export / Import | `Export-Import-Solutions-OnPrem.ps1` (sauvegarde, import, validation, rollback) |
| 6 | Publication | `PublishBuildArtifacts@1` → artefact `exported-solution-<BuildId>` (`condition: succeededOrFailed()`) |

Le mot de passe du compte de service, stocké comme variable secrète, est transmis aux scripts par la variable d'environnement `SVC_PASSWORD`, puis converti en `SecureString`. Il n'apparaît jamais en clair dans la ligne de commande.

---

## Rollback intelligent par composant

Activé par défaut (`enableSmartRollback: true`) :

1. **Sauvegarde** : si la solution existe déjà dans la cible, elle est exportée vers `backup/<Solution>-backup.zip`.
2. **Import** de la nouvelle version, avec publication des personnalisations.
3. **Validation** (`Test-DeployedSolution.ps1`) :
   - chaque workflow listé dans `rollbackCheckWorkflows` doit être **Activated** (`statecode = 1`) ;
   - pour chaque assembly listé dans `rollbackCheckPluginAssemblies`, tous les **SDK message processing steps** doivent être **Enabled** (`statecode = 0`).
4. **Si un composant est en échec** : `Invoke-SmartComponentRollback.ps1` extrait les deux zips et remplace dans `customizations.xml` les nœuds des composants fautifs par leur version sauvegardée :
   - `Workflow` : le nœud du workflow ;
   - `PluginAssembly` : l'assembly, ses `PluginType` et les `SdkMessageProcessingStep` associés.

   Le résultat est reconditionné dans `<Solution>-corrected.zip`.
5. **Réimport** du zip corrigé, suivi d'une **validation finale**. Si la solution est toujours en échec, le job échoue et une intervention manuelle est demandée.

Les autres types de composants (entités, formulaires, vues…) ne sont **volontairement pas** pris en charge : les remplacer partiellement risquerait de corrompre la solution. Le script s'arrête alors explicitement.

---

## Prérequis

- **Azure DevOps Server** (ou Services) avec un dépôt Git contenant ce projet.
- Un **agent auto-hébergé** Windows (pool `DemoOMA` dans le YAML) :
  - Windows PowerShell 5.1 ;
  - accès réseau aux serveurs CRM (même domaine AD) ;
  - module `Microsoft.Xrm.Data.PowerShell` installé, ou accès à la PowerShell Gallery pour l'installation automatique.
- Un **compte de service** avec les droits d'export et d'import de solutions (rôle *System Customizer* ou *System Administrator*) sur les organisations source et cible.
- Dynamics 365 CRM **on-premises** en authentification **AD** ou **IFD** (ADFS).

---

## Configuration

### 1. Environnements — `environments.json`

```json
{
  "CRMDEV6": {
    "DisplayName": "Development",
    "ServerUrl": "https://<serveur-crm>/CRMDEV6",
    "OrganizationName": "CRMDEV6"
  },
  "CRM-DEV7": {
    "DisplayName": "TEST",
    "ServerUrl": "https://<serveur-crm>/CRM-DEV7",
    "OrganizationName": "CRM-DEV7"
  }
}
```

Pour ajouter un environnement : ajouter une entrée ici **et** sa clé dans les listes `values` des paramètres `sourceEnvironment` / `targetEnvironment` du YAML.

### 2. Variable group — `OnPremVars`

Dans *Pipelines → Library*, créer le groupe `OnPremVars` :

| Variable | Exemple | Secret |
|---|---|---|
| `domain` | `MONDOMAINE` | non |
| `authMode` | `AD` ou `IFD` | non |
| `serviceAccountUser` | `svc_crm_deploy` | non |
| `serviceAccountPassword` | `••••••••` | **oui** |

Autoriser ensuite le pipeline à utiliser ce groupe.

### 3. Agent

Enregistrer l'agent auto-hébergé dans le pool `DemoOMA`, ou modifier `pool.name` dans le YAML.

### 4. Pipeline

*Pipelines → New pipeline → Azure Repos Git → Existing YAML file* → `azure-pipelines-solutions-onprem.yml`.

---

## Utilisation

### Déploiement par tag (automatique)

```bash
git tag ReadyToDeploy        # ou Hotfix / Release
git push origin ReadyToDeploy
```

> Un run déclenché par tag ne passe pas par l'écran « Run pipeline » : il utilise les **valeurs par défaut** des paramètres (solution `DemoOMA`, `CRMDEV6 → CRM-DEV7`, `Managed`). Pour redéployer avec le même tag, il faut le supprimer puis le recréer (`git push --delete origin ReadyToDeploy`).

### Déploiement manuel

*Run pipeline* → renseigner :

| Paramètre | Valeur par défaut | Description |
|---|---|---|
| `solutionName` | `DemoOMA` | `uniquename` exact de la solution (sensible à la casse) |
| `sourceEnvironment` | `CRMDEV6` | Organisation d'où la solution est exportée |
| `targetEnvironment` | `CRM-DEV7` | Organisation où elle est importée |
| `solutionType` | `Managed` | Type d'export |
| `enableSmartRollback` | `true` | Active la sauvegarde, la validation et le rollback |
| `rollbackCheckWorkflows` | *(vide)* | Workflows à valider, séparés par des virgules |
| `rollbackCheckPluginAssemblies` | *(vide)* | Plugin assemblies à valider, séparés par des virgules |

> Le nom de la solution (`uniquename`) ne doit **jamais** changer d'une livraison à l'autre : c'est lui qui permet à Dynamics de mettre à jour la solution existante.

---

## Exécution locale des scripts

```powershell
$pwd = Read-Host "Mot de passe du compte de service" -AsSecureString

# Test de connexion
.\Connect-OnPrem.ps1 -AuthMode AD -ServerUrl "https://<serveur-crm>/CRMDEV6" `
    -Domain "MONDOMAINE" -ServiceAccountUser "svc_crm_deploy" -ServiceAccountPassword $pwd

# Déploiement d'une solution avec rollback intelligent
.\Export-Import-Solutions-OnPrem.ps1 `
    -SolutionName "DemoOMA" -BuildDirectory ".\out" `
    -AuthMode AD -Domain "MONDOMAINE" `
    -SourceServerUrl "https://<serveur-crm>/CRMDEV6" `
    -TargetServerUrl "https://<serveur-crm>/CRM-DEV7" `
    -ServiceAccountUser "svc_crm_deploy" -ServiceAccountPassword $pwd `
    -SolutionType Managed -EnableSmartRollback `
    -RollbackCheckWorkflows "Mon workflow" -RollbackCheckPluginAssemblies "MonPlugin"

# Mode batch : plusieurs solutions dans l'ordre du manifeste
.\Export-Import-Solutions-OnPrem.ps1 -ManifestPath ".\manifest.json" -BuildDirectory ".\out" ...
```

Format du `manifest.json` attendu par le mode batch :

```json
{ "solutions": [ { "name": "SolutionCore", "order": 1 }, { "name": "SolutionUI", "order": 2 } ] }
```

> Les scripts sont volontairement écrits en **ASCII pur** (sans accents) : Windows PowerShell 5.1 a besoin d'un BOM UTF-8 pour lire correctement les caractères non-ASCII, et ce BOM est souvent perdu lors d'un checkout Git.

---

## Limites connues et pistes d'amélioration

- **Mode IFD** : `-HomeRealmUrl` n'est pas transmis par le YAML, et `Export-Import-Solutions-OnPrem.ps1` ne l'ajoute pas à sa chaîne de connexion IFD. Seul le mode **AD** est opérationnel de bout en bout.
- **Sauvegarde d'une solution managed** : Dynamics n'autorise pas l'export d'une solution installée en *managed*. Si la cible a reçu la solution en `Managed`, la sauvegarde échoue (avertissement) et le rollback devient impossible. Piste : utiliser comme référence le zip publié par le dernier build réussi.
- **Validation vide par défaut** : sans workflows ni assemblies listés, la validation est toujours « saine ». C'est notamment le cas des runs déclenchés par tag, qui utilisent les paramètres par défaut.
- **Validation TLS désactivée** dans `Connect-OnPrem.ps1` (`ServerCertificateValidationCallback = { $true }`) : à remplacer par l'import du certificat de l'autorité interne sur l'agent.
- **Rollback par composant** : les XPath doivent correspondre au format réel de `customizations.xml`. Le XAML des workflows et les DLL des plugins sont stockés comme fichiers séparés dans le zip. À valider sur un export réel avant un usage en production.
- **Agent sans accès Internet** : `Install-Module` échoue, il faut préinstaller le module ou passer par un dépôt PowerShell interne.
- **Évolutions possibles** : étapes multi-environnements avec approbations (`environments` + `deployment jobs`), contrôle de version de solution, notification Teams ou e-mail, tests fonctionnels (EasyRepro, Web API).

---

## Auteur

**Roudayna Kouka** — étudiante en génie logiciel (FST), spécialisation Cloud, DevOps & DevSecOps
GitHub : [@roudayn-kouka](https://github.com/roudayn-kouka)

Projet réalisé dans le cadre de mon stage chez **Inetum Tunisie** (automatisation DevOps de Dynamics 365 CRM on-premises).
