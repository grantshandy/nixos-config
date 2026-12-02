{
  identity.homelab = {
    dns = "summerhillnet.duckdns.org";
  };

  identity.user = {
    name = "grant";
    description = "Grant Handy";
  };

  identity.ssh = {
    userKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIaZ9pBCPNIueogJ+28JBgwg8oGVFl8UxCyG4PJT5syC grant@radon"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE/3ShunvZsf43FQUOBrZfquVTR1VEWrI6KbdfCoh71U grant@xenon"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP59990ax7Hh7lz8nEKrSj5ka7XJLRGeBN1i7yo66Ztd grant@helium"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPdkD2TTpVhkCoW0Gy8n27X0/S/hkJ+pRigjpj+tNSTY grant@neon"
    ];
    hostKeys = {
      krypton = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICJmasqg4lanXXND8Ws6ZuynICoixLjh14uR0z5Pppvj root@krypton";
      radon = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEjjPwIi6YaqCNSnBv0GR4x7u66rCgehBUdSMR5DRKPf root@radon";
      xenon = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAeo58eXx9y4YGGJMVGyqqJhWn+NiRz32igHrwfWDLKa root@xenon";
      helium = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAQYJFEU5WI9L1/YHxpai37pINsj6iQHLH6HZc/U/BAi root@helium";
      neon = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAII2Xj3zkcjeTRzxrgOvV3dIPeeyi131qWawF6Pum18C/ root@neon";
    };
  };

  identity.git = {
    name = "grantshandy";
    email = "granthandy@proton.me";
  };

  identity.firefox = {
    defaultEngine = "ddg";

    extensions = [
      "ublock-origin"
      "darkreader"
      "proton-pass"
      "youtube-shorts-block"
      "return-youtube-dislikes"
    ];

    bookmarks = {
      Mail = "https://mail.proton.me";
      Calendar = "https://calendar.proton.me";
      Spotify = "https://open.spotify.com";
      GitHub = "https://github.com";
      "NixOS Wiki" = "https://wiki.nixos.org/wiki/NixOS_Wiki";
      Papago = "https://papago.naver.com";
      Canvas = "https://utah.instructure.com";
      Thesaurus = "https://www.powerthesaurus.org/";
    };

    searchEngines = {
      homemanager = "https://home-manager-options.extranix.com/?query={s}&release=master";
      hanjadict = "https://koreanhanja.app/{s}";
      koverb = "https://koreanverb.app/?search={s}";
    };
  };
}
