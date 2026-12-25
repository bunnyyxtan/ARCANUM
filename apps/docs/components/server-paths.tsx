// Who runs each step when an agent uses the hosted server, and when it uses the local one.
const PATHS = [
  {
    title: "Hosted server",
    text: "Reads and dry runs. It has no key and no way to pay.",
    steps: [
      { by: "You", name: "Your AI app", does: "Asks a question in plain English" },
      { by: "Arcanum", name: "mcp.thearcanum.in", does: "Offers four read-only tools" },
      { by: "Arc", name: "Wallet contract", does: "Gives the answer. Nothing is sent" },
    ],
  },
  {
    title: "Local server",
    text: "The same tools, plus payments from one wallet you choose.",
    steps: [
      { by: "You", name: "Your AI app or agent", does: "Asks for a payment" },
      { by: "You", name: "arcanum-mcp", does: "Checks it, and signs with the agent's key" },
      { by: "Arcanum", name: "Receipt service", does: "Signs a record of the decision" },
      { by: "Arc", name: "Wallet contract", does: "Pays, holds, freezes or refuses" },
    ],
  },
];

export function ServerPaths() {
  return (
    <div className="arc-paths">
      {PATHS.map((path) => (
        <section key={path.title} className="arc-path" aria-label={path.title}>
          <p className="arc-path-title">{path.title}</p>
          <p className="arc-path-text">{path.text}</p>
          <ol>
            {path.steps.map((step) => (
              <li key={step.name}>
                <span className="arc-path-by">{step.by}</span>
                <span className="arc-path-step">
                  <strong>{step.name}</strong>
                  <span>{step.does}</span>
                </span>
              </li>
            ))}
          </ol>
        </section>
      ))}
    </div>
  );
}
