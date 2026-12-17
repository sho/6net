// Handles WebAuthn passkey sign-in (/login) and registration (/account)
// without inline scripts or eval, under strict script-src 'self' CSP.
(function () {
  "use strict";

  function fromBase64Url(str) {
    const padded = str.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (str.length % 4)) % 4);
    const binary = atob(padded);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  }

  function toBase64Url(buffer) {
    const bytes = new Uint8Array(buffer);
    let binary = "";
    for (let i = 0; i < bytes.length; i++) {
      binary += String.fromCharCode(bytes[i]);
    }
    return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
  }

  function showProblem(el, message) {
    if (!el) return;
    el.textContent = message;
    el.hidden = false;
  }

  function clearProblem(el) {
    if (!el) return;
    el.textContent = "";
    el.hidden = true;
  }

  async function postJson(url, csrfToken, payload) {
    const response = await fetch(url, {
      method: "POST",
      credentials: "same-origin",
      headers: {
        "accept": "application/json",
        "content-type": "application/json",
        "x-csrf-token": csrfToken
      },
      body: JSON.stringify(payload)
    });

    let data = {};
    try {
      data = await response.json();
    } catch (_err) {
      data = {};
    }

    return { ok: response.ok, status: response.status, data };
  }

  const signInForm = document.getElementById("passkey-sign-in-form");
  if (signInForm) {
    signInForm.addEventListener("submit", async function (event) {
      event.preventDefault();
      const problemEl = document.getElementById("passkey-problem");
      const button = document.getElementById("passkey-sign-in");
      clearProblem(problemEl);

      if (!window.PublicKeyCredential || !navigator.credentials) {
        showProblem(problemEl, "This browser does not support passkeys.");
        return;
      }

      const csrf = signInForm.querySelector('input[name="_csrf_token"]').value;
      const returnTo = signInForm.querySelector('input[name="return_to"]').value;
      const optionsUrl = signInForm.getAttribute("action");
      const verifyUrl = signInForm.dataset.verifyUrl;

      button.disabled = true;
      try {
        const optsRes = await postJson(optionsUrl, csrf, { return_to: returnTo });
        if (!optsRes.ok) {
          showProblem(problemEl, optsRes.data.message || "Could not start passkey sign-in.");
          return;
        }

        const publicKey = Object.assign({}, optsRes.data, {
          challenge: fromBase64Url(optsRes.data.challenge),
          allowCredentials: (optsRes.data.allowCredentials || []).map(function (c) {
            return Object.assign({}, c, { id: fromBase64Url(c.id) });
          })
        });

        const credential = await navigator.credentials.get({ publicKey: publicKey });
        if (!credential || !credential.response) {
          showProblem(problemEl, "Passkey sign-in was cancelled.");
          return;
        }

        const verifyRes = await postJson(verifyUrl, csrf, {
          credentialId: toBase64Url(credential.rawId),
          authenticatorData: toBase64Url(credential.response.authenticatorData),
          clientDataJSON: toBase64Url(credential.response.clientDataJSON),
          signature: toBase64Url(credential.response.signature),
          userHandle: credential.response.userHandle ? toBase64Url(credential.response.userHandle) : ""
        });

        if (verifyRes.ok && verifyRes.data.redirect_to) {
          window.location.assign(verifyRes.data.redirect_to);
        } else {
          showProblem(problemEl, verifyRes.data.message || "That passkey did not work.");
        }
      } catch (err) {
        if (err && err.name === "NotAllowedError") {
          showProblem(problemEl, "Passkey sign-in was cancelled.");
        } else {
          showProblem(problemEl, "Passkey sign-in failed. Try again or use another method.");
        }
      } finally {
        button.disabled = false;
      }
    });
  }

  const registerForm = document.getElementById("passkey-register-form");
  if (registerForm) {
    registerForm.addEventListener("submit", async function (event) {
      event.preventDefault();
      const problemEl = document.getElementById("passkey-problem");
      const button = document.getElementById("passkey-register");
      const nameInput = document.getElementById("passkey-name");
      clearProblem(problemEl);

      if (!window.PublicKeyCredential || !navigator.credentials) {
        showProblem(problemEl, "This browser does not support passkeys.");
        return;
      }

      const name = (nameInput.value || "").trim();
      if (!name) {
        showProblem(problemEl, "Enter a label for this passkey.");
        return;
      }

      const csrf = registerForm.querySelector('input[name="_csrf_token"]').value;
      const optionsUrl = registerForm.getAttribute("action");
      const registerUrl = registerForm.dataset.registerUrl;

      button.disabled = true;
      try {
        const optsRes = await postJson(optionsUrl, csrf, {});
        if (!optsRes.ok) {
          showProblem(problemEl, optsRes.data.message || "Could not start passkey registration.");
          return;
        }

        const publicKey = Object.assign({}, optsRes.data, {
          challenge: fromBase64Url(optsRes.data.challenge),
          user: Object.assign({}, optsRes.data.user, {
            id: fromBase64Url(optsRes.data.user.id)
          }),
          excludeCredentials: (optsRes.data.excludeCredentials || []).map(function (c) {
            return Object.assign({}, c, { id: fromBase64Url(c.id) });
          })
        });

        const credential = await navigator.credentials.create({ publicKey: publicKey });
        if (!credential || !credential.response) {
          showProblem(problemEl, "Passkey registration was cancelled.");
          return;
        }

        const regRes = await postJson(registerUrl, csrf, {
          name: name,
          clientDataJSON: toBase64Url(credential.response.clientDataJSON),
          attestationObject: toBase64Url(credential.response.attestationObject)
        });

        if (regRes.ok) {
          window.location.reload();
        } else {
          showProblem(problemEl, regRes.data.message || "Could not register that passkey.");
        }
      } catch (err) {
        if (err && err.name === "NotAllowedError") {
          showProblem(problemEl, "Passkey registration was cancelled.");
        } else if (err && err.name === "InvalidStateError") {
          showProblem(problemEl, "This passkey is already registered.");
        } else {
          showProblem(problemEl, "Passkey registration failed. Try again.");
        }
      } finally {
        button.disabled = false;
      }
    });
  }
})();
