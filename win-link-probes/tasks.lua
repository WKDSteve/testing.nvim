-- tasks.nvim: a tree view shows the number of open tasks at the folders of the vault.
-- lua/tasks_nvim/integrations/tree_counts.lua, badge_paths(): the badges are kept for the vault as configured and for its
-- real folder; a tree that is opened in the working directory has the name getcwd() reports.
--   nvim --clean -l win-link-probes/tasks.lua <tasks.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("tasks", { branch = "esp/link-named-buffers", sha = "1b0a202" })

P.run(function(real, link)
  local index = require("tasks_nvim.index")
  P.write(real .. "/area/ROADMAP/TASKS.md", { index.GENERATED_MARK, "# area — offene Tasks (3)" })
  vim.fn.mkdir(real .. "/area/ROADMAP/tasks", "p")
  P.write(real .. "/area/ROADMAP/tasks/one.md")
  local counts = require("tasks_nvim.integrations.tree_counts")
  local vault = require("tasks_nvim.vault")
  local fsio = require("tasks_nvim.fsio")
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local cwd = P.cd(c[1])
    vault.set_root(c[2])
    counts.refresh(true)
    local badge = counts.badge(counts.norm(cwd) .. "/area")
    P.case(
      badge ~= nil and badge.text == "3",
      "a tree in the working directory shows the count",
      cwd,
      c[2],
      badge
    )
    local file = "/area/ROADMAP/tasks/one.md"
    local _, name = P.open(c[1] .. file)
    P.case(
      fsio.same_file(name, c[2] .. file),
      "the buffer of a task is found",
      name,
      c[2] .. file,
      false
    )
    local id = require("tasks_nvim.ui.steps_watch").task_id(vim.api.nvim_get_current_buf())
    P.case(id == "area/one", "the open file is known as the task", name, c[2], id)
  end
  vault.set_root(nil)
end)
