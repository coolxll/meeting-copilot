import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { BridgePanel } from "../../src/ui/BridgePanel";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <BridgePanel mode="options" />
  </StrictMode>,
);
