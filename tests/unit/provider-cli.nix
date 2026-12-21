{ pkgs, documentationEnabled }:
import ../../packages/hostenv-provider/test {
  inherit pkgs documentationEnabled;
}
