{
  outputs =
    { self, ... }@args:
    let
      inputs = ((import ./.tack) { overrides = args.tackOverrides or { }; }) // {
        self = self';
      };
      self' = outputs // {
        inherit inputs;
        inherit (self) outPath;
      };
      outputs = inputs.flake-parts.lib.mkFlake { inherit inputs; } (inputs.import-tree ./modules);
    in
    outputs;
}
