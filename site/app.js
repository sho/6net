// Copy the commands in the Get started block, without their prompts and comments.
const copy = document.querySelector("#copy");
const status = document.querySelector("#copy-status");
const source = document.querySelector("#commands");

const commands = () =>
  source.textContent
    .split("\n")
    .filter((line) => line.startsWith("$ "))
    .map((line) => line.slice(2))
    .join("\n");

let reset;
copy.addEventListener("click", async () => {
  clearTimeout(reset);
  try {
    await navigator.clipboard.writeText(commands());
    copy.textContent = "Copied";
    copy.dataset.state = "done";
    status.textContent = "Commands copied to the clipboard.";
  } catch {
    delete copy.dataset.state;
    copy.textContent = "Select to copy";
    status.textContent = "The clipboard is unavailable. Select the commands to copy them.";
  }
  reset = setTimeout(() => {
    copy.textContent = "Copy";
    delete copy.dataset.state;
  }, 2000);
});
