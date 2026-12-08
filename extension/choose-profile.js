// The router opens this page in place of a link whose rule, or the fallback for links from other apps, says to ask.
// The link is in the hash. The service worker opens it in the profile the user picks.
const url = decodeURIComponent(location.hash.slice(1));
const site = document.querySelector("#site");
const choices = document.querySelector("#choices");
const remember = document.querySelector("#remember");
const rememberLabel = document.querySelector("#remember-label");
const result = document.querySelector("#result");
const openHere = document.querySelector("#open-here");

void showChoices();

async function showChoices() {
  if (!/^https?:\/\//i.test(url)) {
    result.textContent = "This page has no link to open.";
    return;
  }
  const { protocol, host } = new URL(url);
  site.textContent = `${protocol}//${host}`;
  rememberLabel.textContent = `Always open ${host} in the profile I choose`;
  let profiles = [];
  let thisProfile = null;
  try {
    const [connection, routing] = await Promise.all([
      chrome.runtime.sendMessage({ type: "check-profilebar" }),
      chrome.runtime.sendMessage({ type: "get-link-routing" }),
    ]);
    profiles = connection?.profiles ?? [];
    thisProfile = routing?.profileDirectory ?? null;
  } catch (error) {
    console.error("Could not list the profiles:", error);
  }
  if (profiles.length === 0) {
    result.textContent = "ProfileBar is not connected, so it can't list your profiles. Open ProfileBar, then reload "
      + "this page.";
    openHere.href = url;
    openHere.hidden = false;
    return;
  }
  choices.replaceChildren(...profiles.map((profile) => choiceButton(profile, profile.directory === thisProfile)));
  choices.querySelector("button").focus();
}

function choiceButton({ directory, title }, isThisProfile) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = isThisProfile ? `${title} (this profile)` : title;
  button.addEventListener("click", () => void choose(directory));
  return button;
}

// A profile other than this one closes this tab once the link opens there.
async function choose(profileDirectory) {
  setChoicesEnabled(false);
  result.textContent = "";
  let response = null;
  try {
    response = await chrome.runtime.sendMessage({
      type: "open-in-profile", url, profileDirectory, remember: remember.checked,
    });
  } catch (error) {
    console.error("Could not open the link:", error);
  }
  if (response?.ok) return;
  result.textContent = response?.message ?? "ProfileBar could not open the link. Try again.";
  setChoicesEnabled(true);
}

function setChoicesEnabled(enabled) {
  for (const button of choices.querySelectorAll("button")) button.disabled = !enabled;
}
