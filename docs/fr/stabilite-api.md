# Stabilité de l’API

<!-- source-sha256: 1b7eb2503ed9731ff87801535841037d812eeaf961a5ffbd973f28e5766c15e9 -->

Bazig précède la version 1.0. Les versions mineures peuvent modifier l’API publique selon la politique ci-dessous.

## Périmètre public

- Tout ce qui est accessible depuis le module racine `bazig` et les fichiers racine des modules `bazig_*` nommés.
- Les commandes et options de la CLI, les clés de configuration et les variables d’environnement.
- L’organisation des fichiers générés et les sorties des générateurs OpenAPI et TypeScript.

Les chemins qui ne sont pas réexportés et les déclarations marquées `// internal` restent internes.

## Inventaire de l’API

[api-surface.txt](../../api-surface.txt) répertorie les déclarations publiques, les champs de `Config`, les variables d’environnement et le texte de `bazig --help`. `python tests/api_surface.py` échoue à la moindre différence, afin que chaque modification de l’API fasse l’objet d’une revue. Après une modification volontaire, lancez `python tests/api_surface.py --update`, examinez le diff et incluez-le dans le commit.

La comparaison porte sur la première ligne de chaque signature. Certaines retouches sans effet sur l’API nécessitent donc une mise à jour de l’inventaire.

## Dépréciation

À partir de la version 0.1.0, un symbole public est signalé comme obsolète pendant une version mineure avant d’être supprimé.

1. Ajoutez le commentaire de documentation `/// Deprecated since X.Y: use Z.`. Zig 0.17.1 n’émet aucun avertissement de dépréciation à la compilation. Le commentaire et l’inventaire portent cet avertissement.
2. Mentionnez le symbole dans les notes de mise à niveau de cette version.
3. Consignez sa suppression dans le [journal des modifications](../../CHANGELOG.md) lorsqu’elle intervient.

Lorsqu’une rupture ne peut pas être précédée d’une dépréciation, par exemple pour corriger une faille de sécurité, elle est signalée dans les notes de mise à niveau de la version concernée.

## Versions prises en charge

Chaque version mineure de Bazig prend en charge une seule version de Zig. La [matrice de compatibilité](compatibilite.md) indique cette version ainsi que les bases de données, Redis, Node, les navigateurs et les systèmes pris en charge. Un changement de version de Zig relève d’une version mineure.

## Vérifier une mise à niveau

Exécutez `zig build test` dans votre application avant et après avoir changé la version épinglée de Bazig. Suivez les notes de mise à niveau de la version cible dans le [journal des modifications](../../CHANGELOG.md).
