// ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
// See top level LICENSE.txt file for license terms.
/* Starts the page. dashboard.build writes it after the data and dashboard.js.

   The page carries its data gzip-compressed, then base64-encoded, in #dashboard-data:
   about a tenth of the size of the JSON, so that the page opens and downloads quickly.
   A 30 MB page showed only its header for about a minute on a slow connection, and
   readers took it for a broken page. This script unpacks the data with the browser's
   DecompressionStream, puts them where dashboard.js reads them (window.__DASHBOARD__)
   and then runs dashboard.js, which the page carries as text in #dashboard-app.

   Until the page draws its first tab, #loading tells the reader that the data are
   loading, or why the page cannot open. The first tab replaces #loading, so an error
   after that does not change the page.

   ES5 syntax on purpose: a browser that is too old for DecompressionStream must still
   run this script, to tell the reader why the page does not open. */
(function () {
  var note = document.getElementById("loading");
  function fail(text) {
    if (note && note.isConnected) {
      note.textContent = text;
      note.className = "loading failed";
    }
  }
  window.addEventListener("error", function () {
    fail("This page could not open. Open it again. If the problem continues, use a newer web browser.");
  });
  if (typeof DecompressionStream === "undefined" || typeof Response === "undefined" ||
      typeof Blob === "undefined" || !Blob.prototype.stream) {
    fail("This page needs a newer web browser: Chrome or Edge 80 or later, Firefox 113 or later, or Safari 16.4 or later.");
    return;
  }
  var bin = atob(document.getElementById("dashboard-data").textContent.trim());
  var bytes = new Uint8Array(bin.length);
  for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  new Response(new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"))).text()
    .then(function (text) {
      window.__DASHBOARD__ = JSON.parse(text);
      var app = document.createElement("script");
      app.textContent = document.getElementById("dashboard-app").textContent + "\n//# sourceURL=dashboard.js";
      document.body.appendChild(app);
    })
    .catch(function () {
      fail("This page could not read its data. Download the page again, or use a newer web browser.");
    });
})();
