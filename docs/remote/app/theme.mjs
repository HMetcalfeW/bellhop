const palettes = {
  glacier: ["#2975ff", "#1ae7ec", "#7842fc"],
  iris: ["#9053ff", "#ef74ed", "#495dff"],
  ember: ["#e23468", "#ffb455", "#8b3fff"],
  jade: ["#10977a", "#b9fc75", "#1381e3"],
  pearl: ["#8595bc", "#ffe6cf", "#c79ab9"],
  dune: ["#d0a878", "#ffe3bc", "#725a50"],
};
const finishes = ["silk", "mist", "rim"];

export const classic = { v: 1, palette: "classic", finish: "silk", light: 60 };

export function validTheme(value) {
  return value?.v === 1 &&
    (["classic", "focus"].includes(value.palette) || Object.hasOwn(palettes, value.palette)) &&
    finishes.includes(value.finish) &&
    Number.isInteger(value.light) && value.light >= 10 && value.light <= 100 && value.light % 5 === 0;
}

export function applyTheme(root, value) {
  const { palette, finish, light } = validTheme(value) ? value : classic;
  const stops = palettes[palette];
  root.dataset.palette = palette;
  root.dataset.finish = stops ? finish : "";
  root.style.setProperty("--strength", `${light * .32}%`);
  if (stops) {
    for (const [index, property] of ["--base", "--light", "--shadow"].entries()) {
      root.style.setProperty(property, stops[index]);
    }
  }
}

export function bindAppearance(doc, onFollow) {
  const get = (id) => doc.getElementById(id);
  const follow = get("follow-mac");
  const controls = ["palette", "finish", "intensity"].map(get);
  let local = classic;
  let following = false;
  let remote = null;
  try {
    const saved = JSON.parse(localStorage.getItem("bellhop-app-appearance"));
    if (validTheme(saved?.local)) local = saved.local;
    following = saved?.following === true;
  } catch {
    // The user can still change appearance for this session.
  }

  function display() {
    follow.checked = following;
    const value = following ? remote ?? classic : local;
    const [palette, finish, intensity] = controls;
    palette.value = value.palette;
    finish.value = value.finish;
    intensity.value = value.light;
    palette.disabled = following;
    finish.disabled = intensity.disabled = following || !Object.hasOwn(palettes, value.palette);
    applyTheme(doc.documentElement, value);
  }

  function save() {
    try {
      localStorage.setItem("bellhop-app-appearance", JSON.stringify({ local, following }));
    } catch {
      // The current selection can still be rendered.
    }
    display();
  }

  follow.onchange = () => {
    following = follow.checked;
    save();
    if (following) onFollow();
  };

  for (const control of controls) {
    control.oninput = () => {
      local = { v: 1, palette: controls[0].value, finish: controls[1].value, light: Number(controls[2].value) };
      save();
    };
  }

  display();
  return {
    following: () => following,
    setRemote(value) {
      remote = validTheme(value) ? value : null;
      display();
    },
  };
}
