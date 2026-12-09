fetch("/api/hello")
  .then((r) => r.json())
  .then((data) => {
    const app = document.querySelector("#app");
    if (app) app.textContent = `hello ${data.hello}`;
  });
