import * as z from "zod";

/**
 * Roles the browser may hand out. Postgres also has the backend-only
 * `operator` capability (added for anomaly/review workers); it is deliberately
 * not an invite role.
 */
export const workspaceRoleSchema = z.enum(["owner", "admin", "approver", "viewer"]);

export const orgCreateInputSchema = z.object({
  name: z.string().trim().min(2, "Give your workspace a name").max(120),
});

/** The name a person chooses for themselves in the console. Plain text, no control characters. */
export const profileNameInputSchema = z.object({
  displayName: z
    .string()
    .trim()
    .min(1, "Enter a name")
    .max(40, "Use 40 characters or fewer")
    .regex(/^[^\p{Cc}\p{Cf}]+$/u, "Use letters, numbers and punctuation only"),
});

export const orgMemberAddInputSchema = z.object({
  walletAddress: z.string().regex(/^0x[0-9a-fA-F]{40}$/, "Enter a valid wallet address"),
  // A teammate arrives read-only unless the owner says otherwise.
  role: workspaceRoleSchema.default("viewer"),
});

export const orgMemberRemoveInputSchema = z.object({
  walletAddress: z.string().regex(/^0x[0-9a-fA-F]{40}$/, "Enter a valid wallet address"),
});

export const orgUpdateInputSchema = z.object({
  name: z.string().min(2).max(120),
});
