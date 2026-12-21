// Copy buttons. Each starts hidden, so a page without JavaScript shows no
// button that does nothing. `data-copy` holds the text to copy;
// `data-copy-from` names the element whose text it copies instead.
for (const button of document.querySelectorAll("button[data-copy], button[data-copy-from]")) {
  if (!navigator.clipboard) continue;

  button.hidden = false;
  const label = button.getAttribute("aria-label") || "Copy";
  const text = button.querySelector(".copy-text");
  let timer;

  button.addEventListener("click", async () => {
    const from = button.dataset.copyFrom && document.getElementById(button.dataset.copyFrom);
    const value = from ? from.textContent.trim() : button.dataset.copy;
    if (value == null) return;

    try {
      await navigator.clipboard.writeText(value);
    } catch {
      return;
    }

    clearTimeout(timer);
    button.classList.add("copied");
    button.setAttribute("aria-label", "Copied");
    if (text) text.textContent = "Copied";

    timer = setTimeout(() => {
      button.classList.remove("copied");
      button.setAttribute("aria-label", label);
      if (text) text.textContent = "Copy";
    }, 1600);
  });
}
