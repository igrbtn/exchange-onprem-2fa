const $ = id => document.getElementById(id);
sessionStorage.removeItem("rdweb-sso");
$("f")?.addEventListener("submit", async ev => {
  ev.preventDefault();
  $("b").disabled = true;
  $("e").textContent = "";
  try {
    const r = await fetch("/gate/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ username: $("u").value.trim(), password: $("p").value, otp: $("o").value.replace(/\s/g, "") }),
    });
    const d = await r.json();
    if (r.ok) {
      // for sso.js on the next page of this tab, which removes it at once
      sessionStorage.setItem("rdweb-sso", JSON.stringify({ u: d.username, p: $("p").value }));
      location.replace("/RDWeb/webclient/");
      return;
    }
    $("e").textContent = d.error;
  } catch {
    $("e").textContent = "Sign-in is not available now. Try again later.";
  }
  $("b").disabled = false;
  $("o").value = "";
  $("o").focus();
});
