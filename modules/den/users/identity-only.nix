# Identity-only users (Kanidm/SSO — no Unix accounts, no system-access groups)
{
  den.users.registry = {
    # Artemis's Mission Control review accounts, one per grant preset (owner, 2026-12-07).
    # Kanidm persons in mission-control.reviewers only; password credentials set by the
    # owner with a reset token and rotated after the review. Revoke: delete these four and
    # the grants in services/ai/mission-control.nix (one revert of this change).
    artemis-mc-owner = {
      groups = [ "mission-control.reviewers" ];
      classes = [ ];
      identity = {
        displayName = "Artemis (Mission Control owner)";
        email = "artemis-mc-owner@json64.dev";
      };
    };
    artemis-mc-operator = {
      groups = [ "mission-control.reviewers" ];
      classes = [ ];
      identity = {
        displayName = "Artemis (Mission Control operator)";
        email = "artemis-mc-operator@json64.dev";
      };
    };
    artemis-mc-approver = {
      groups = [ "mission-control.reviewers" ];
      classes = [ ];
      identity = {
        displayName = "Artemis (Mission Control approver)";
        email = "artemis-mc-approver@json64.dev";
      };
    };
    artemis-mc-viewer = {
      groups = [ "mission-control.reviewers" ];
      classes = [ ];
      identity = {
        displayName = "Artemis (Mission Control viewer)";
        email = "artemis-mc-viewer@json64.dev";
      };
    };
    json = {
      groups = [ "admins" ];
      classes = [ ];
    };

    json_user = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Jason-user";
        email = "jason_user@json64.dev";
      };
    };

    greco = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Jason Greco";
        email = "jasonagreco@gmail.com";
      };
    };

    taiche = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Chris Tai";
        email = "christai@gmail.com";
      };
    };

    jennism = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Jennifer Ng";
        email = "jenn.ng@gmail.comm";
      };
    };

    hugs = {
      groups = [
        "users"
        "grafana.server-admins"
      ];
      classes = [ ];
      identity.displayName = "Shawn";
      # TODO: Add email
    };

    ellen = {
      groups = [ "users" ];
      classes = [ ];
    };

    jenn = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Jennifer Griffith-Delgado";
        email = "jdg9843@gmail.com";
      };
    };

    zogger = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Pradeep Gollakota";
        email = "pradeepg26@gmail.com";
      };
    };

    vincentpierre = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Vincent Pierre Berges";
        email = "vpsmbb@gmail.com";
      };
    };

    you = {
      groups = [ "admins" ];
      classes = [ ];
      identity = {
        displayName = "You Zhou";
        email = "youzhou43@gmail.com";
      };
    };

    yiran = {
      groups = [ "admins" ];
      classes = [ ];
      identity = {
        displayName = "Yiran Tao";
        email = "tyrimpossible@gmail.com"; # TODO: Confirm
      };
    };

    louisabella = {
      groups = [ "users" ];
      classes = [ ];
      identity = {
        displayName = "Jei Jiao";
        email = "rabbit721@gmail.com"; # TODO: Confirm
      };
    };

    # Media-only accounts: Jellyfin (and Seerr through it), none of the `users` grants.
    lowsypunk = {
      groups = [ "media.access" ];
      classes = [ ];
      identity = {
        displayName = "Alec";
        email = "dontforgetalec@gmail.com";
      };
    };

    matildabutter = {
      groups = [ "media.access" ];
      classes = [ ];
      identity = {
        displayName = "Elle";
        email = "lesliebritney@aol.com";
      };
    };
  };
}
