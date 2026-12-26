"use strict";
self.addEventListener("push", (event) => {
  event.waitUntil(self.registration.showNotification("Boss", {
    body: "Boss needs you.",
    tag: "boss-needs-owner",
    renotify: true,
    data: { url: "/" },
  }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const open = await clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const client of open) {
      if ("focus" in client) return client.focus();
    }
    return clients.openWindow("/");
  })());
});
