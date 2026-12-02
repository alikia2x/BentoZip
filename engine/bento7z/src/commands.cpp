#include "bento7z/commands.hpp"

#include <bit7z/bitexception.hpp>

#include <exception>
#include <iostream>

namespace bento7z {

CommandHandler::CommandHandler(const std::string& lib_path)
    : lib_(lib_path) {}

void CommandHandler::execute(const Request& req) {
    try {
        if (req.command == "list") {
            handle_list(req);
        } else if (req.command == "compress") {
            handle_compress(req);
        } else if (req.command == "extract") {
            handle_extract(req);
        } else if (req.command == "add") {
            handle_add(req);
        } else if (req.command == "delete") {
            handle_delete(req);
        } else if (req.command == "rename") {
            handle_rename(req);
        } else if (req.command == "test") {
            handle_test(req);
        } else if (req.command == "move") {
            handle_move(req);
        } else if (req.command == "update_password") {
            handle_update_password(req);
        } else {
            make_error(req.id, "Unknown command: " + req.command, "UNKNOWN_COMMAND")
                .write(std::cout);
        }
    } catch (const bit7z::BitException& ex) {
        make_error(req.id, ex.what(), "BIT7Z_ERROR").write(std::cout);
    } catch (const std::exception& ex) {
        make_error(req.id, ex.what(), "INTERNAL_ERROR").write(std::cout);
    }
}

} // namespace bento7z
