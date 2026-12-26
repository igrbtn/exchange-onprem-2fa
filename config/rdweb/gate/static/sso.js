// Signs in to the Microsoft web client with the account that has just passed /gate/.
// After a page reload there is nothing to pass on and the client shows its own form.
(() => {
  const raw = sessionStorage.getItem("rdweb-sso");
  sessionStorage.removeItem("rdweb-sso");
  if (!raw) return;
  let cred = JSON.parse(raw);
  const FIELD = ".rdweb-credentials-modal-container__textfield input";
  const style = document.createElement("style");
  style.textContent = ".ms-Dialog-main{visibility:hidden}";   // no flash of the filled form
  document.documentElement.append(style);
  const show = () => style.remove();
  setTimeout(show, 8000);                                      // refused by RD Web: let the user see why
  const put = (el, v) => {
    // React ignores a plain assignment
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(el, v);
    el.dispatchEvent(new Event("input", { bubbles: true }));
  };
  const watch = new MutationObserver(() => {
    if (!cred) {
      if (!document.querySelector(FIELD)) { watch.disconnect(); show(); }
      return;
    }
    const [user, pass] = document.querySelectorAll(FIELD);
    if (!user || !pass) return;
    const { u, p } = cred;
    cred = null;
    put(user, u);
    put(pass, p);
    setTimeout(() => pass.closest(".ms-Dialog-main").querySelector(".ms-Button--primary").click(), 50);
  });
  watch.observe(document.documentElement, { childList: true, subtree: true });
})();
