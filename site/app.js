const grant = document.querySelector("#grant");
grant.addEventListener("click", () => {
  const permitted = grant.getAttribute("aria-checked") !== "true";
  grant.setAttribute("aria-checked", String(permitted));
  document.querySelector(".network").classList.toggle("off", !permitted);
  document.querySelector("#grant-state").textContent = permitted
    ? "SSH access permitted"
    : "SSH access denied";
  document.querySelector("#route-status").textContent = permitted
    ? "route: permitted"
    : "route: denied";
});
const copy = document.querySelector("#copy");
copy.addEventListener("click", async () => {
  const commands =
    "gentility login\ngentility net join\ngentility net serve ssh";
  await navigator.clipboard.writeText(commands).then(
    () => {
      copy.textContent = "Copied ✓";
      document.querySelector("#copy-status").textContent =
        "Commands copied to clipboard.";
    },
    () => {
      document.querySelector("#copy-status").textContent =
        "Clipboard unavailable. Select the commands to copy them.";
      copy.textContent = "Select commands below";
    },
  );
});
