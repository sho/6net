// Moves the invitation's token from the link's fragment into the form. It takes
// the token out of the address bar, so it is not left in the browser's history.
const token = new URLSearchParams(location.hash.slice(1)).get("t");

if (token) {
  document.getElementById("token").value = token;
  document.getElementById("continue").disabled = false;
  history.replaceState(null, "", location.pathname);
} else {
  document.getElementById("no-token").hidden = false;
}
