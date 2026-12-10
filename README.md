# 822.STAT

Petit widget Mac qui surveille l'état du Mac en direct : réseau, processeur, carte graphique,
mémoire et disque. Il se pose en bas à gauche de l'écran secondaire, sur le bureau, et reste
visible sur tous les bureaux (Spaces). Pas d'icône dans le Dock.

## Ce qu'il affiche

Un smiley résume l'état général : **vert** tout va bien, **orange** à surveiller, **rouge** problème.
Les 4 cases se mettent à jour chaque seconde :

- **Réseau** : débit reçu et envoyé, ping internet, courbe des 2 dernières minutes.
- **CPU** : puissance utilisée, température.
- **GPU** : puissance utilisée, température, mémoire graphique.
- **Mémoire** et **Disque** : mémoire utilisée, espace libre.

Un clic sur une case ouvre le détail, avec une phrase qui explique la situation à partir des mesures
(ping de la box et d'internet, pertes, ce qui occupe le processeur, ce qui remplit le disque, etc.).
Le widget revient tout seul aux cases après 30 secondes, ou avec « ‹ Retour ».

En cas de problème grave (surchauffe, disque plein, mémoire saturée, connexion coupée),
une notification macOS dit quoi faire.

## Réglages

Petit engrenage gris en haut à droite du widget → **Réglages** (aussi par clic droit, ou double-clic sur l'app dans Applications) :

- **Forme** : carré, vertical ou horizontal. **Taille** : petit, moyen, grand.
- **Position** : collé au bureau (sous les fenêtres) ou toujours au premier plan.
- **Écran** : secondaire ou principal. Le widget se déplace aussi en le faisant glisser.
- **Alertes urgentes** et **ouverture au démarrage du Mac**.

Pour le fermer : bouton **Quitter 822.STAT** en bas des réglages (ou clic droit → Quitter).

## Installation

1. Télécharge **822.STAT.zip** dans la page *Releases* (version « latest »).
2. Décompresse et glisse **822.STAT** dans le dossier Applications.
3. Première ouverture : clic droit sur l'app → **Ouvrir** → **Ouvrir**
   (ou Réglages Système › Confidentialité et sécurité › « Ouvrir quand même »).
   L'app n'est pas signée par Apple, c'est normal.
4. Accepte les notifications pour recevoir les alertes urgentes.

La liste des capteurs de température trouvés est écrite dans
`~/Library/Logs/822.STAT/capteurs.txt`.
