# Paste only the first two fields of each .pub file: ecdsa-sha2-nistp384 AAAA…
{
  desktop = {
    controller = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBKnmVkcj00Qd2ox3kLYKeY8BOt9VPMyaTRINjxNjRYeP2NkTcgUrrpAlonYTgPtZ58Vf1qzrQjkBq0td6myzQMT98ft6DiTSfgYrG7P0/J4bUw8IDzrbLpWhxDvkjtzidg=="; # controller-key.pub: allowed to log in to the worker
    worker = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBCcyBEYsGzXBJFQxdCPhGzhqXf3VTPtfdllLpByTf4XR6H5MVbIH4nQKk0xQ4NqfEYkNwyNzZ7p4D8U2F0Jl0ahQLoZ6B3RAQKQDQcKjj7bYug038jdoFfUiyjLiFTk6aA=="; # worker-key.pub: pinned by the controller
    workerNix = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBIMcuYt0qMvoAFfJwXuObmrKxX4Q0Iu1KqPeSlWeaAZmaaswgJNj9PejhZIWaRtNz17AjBfa+9x3KDICFPpRXOXiOYWaVq+vnEA8G/z3UDyNpySYI29FVCwinaiOXCuAZA=="; # worker-nix-key.pub: allowed to use the host Nix endpoint
    host = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBNHRvWPj0wvf5JLbonFKsfJmAZP93+6JECAiIaWfr9cVdlda60J5g+ui6ttKQYZXu6CAb/VkajYMBXbHe+5FtWAVIOR5LF+D+9rdtMHkpCj7qmlaWvENXf3Ao68VT+PmRQ=="; # host-key.pub: pinned by the worker
  };
  laptop = {
    controller = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBEnC+9RZa7c0rjkDsbi5oFTsUlyGQOTMbkd4ycq+1z0nbRSRM8IGmzvNXL6ylashCi7C73cCs6Bp3Jc8Hx5wgbaRAqp3xoyioeXtOce16USEU+2U9RAiqpEN8iJUp93+3Q=="; # controller-key.pub: allowed to log in to the worker
    worker = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBECT033wgzn0pp1X43sj1GqkxwAuDSjxpNdl0yV9eupomhLgod86ZXaM8Yzcx8q16ElBmMvnEBjabFdcEI9pBY6oWZKqDD5kH+y5XvbN/2m81kCICkiXv66zp0I9giqfXQ=="; # worker-key.pub: pinned by the controller
    workerNix = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBIgda9B88UJBiMXWWUk/xdDg0Tk+qd/KtjW2zW50mgrtQ9tvdpFoevJwRBPhJEV2xrRK4hk4iOF5BrpOiyyCg2INxtXm0sj7E+SvWjd7XXmKTYMD8y273dhV5MfXm26jZg=="; # worker-nix-key.pub: allowed to use the host Nix endpoint
    host = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBBuFOT2xggnShBu3G7INWc4Uo7Aro6wS11ssGK9BgAbwrllR08qH9EYWAWW7tdnKf471XpfbkW4sOe5R7uRL84hq7sxVL+oTjMAgggVvuMaXbr8+G6b01JZR6q7aER5LXg=="; # host-key.pub: pinned by the worker
  };
}
